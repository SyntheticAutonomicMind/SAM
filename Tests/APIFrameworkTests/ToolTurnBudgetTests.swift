// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import XCTest
@testable import APIFramework

final class ToolTurnBudgetTests: XCTestCase {

    func testStartsUnexhausted() {
        let budget = ToolTurnBudget(limit: 3)
        XCTAssertFalse(budget.isExhausted)
        XCTAssertEqual(budget.remaining, 3)
    }

    func testExhaustsExactlyAtLimit() {
        var budget = ToolTurnBudget(limit: 3)
        budget.record(calls: 2)
        XCTAssertFalse(budget.isExhausted, "Two of three calls must not exhaust the budget")
        XCTAssertEqual(budget.remaining, 1)

        budget.record(calls: 1)
        XCTAssertTrue(budget.isExhausted)

        budget.record(calls: 5)
        XCTAssertTrue(budget.isExhausted, "Recording past the limit must stay exhausted")
        XCTAssertEqual(budget.remaining, 0, "Remaining must not go negative")
    }

    func testSingleBatchCanOvershoot() {
        var budget = ToolTurnBudget(limit: 2)
        budget.record(calls: 5)
        XCTAssertTrue(budget.isExhausted)
        XCTAssertEqual(budget.used, 5)
    }
}
