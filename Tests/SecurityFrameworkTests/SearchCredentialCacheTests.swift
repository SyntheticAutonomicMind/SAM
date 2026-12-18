// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import XCTest
@testable import SecurityFramework

final class SearchCredentialCacheTests: XCTestCase {

    /// Unwraps the double optional: `.none` is "not cached", `.some(nil)` is
    /// a cached "nothing stored".
    private func cachedValue(_ cached: String??, file: StaticString = #filePath, line: UInt = #line) -> String? {
        guard let inner = cached else {
            XCTFail("expected a cached entry", file: file, line: line)
            return nil
        }
        return inner
    }

    func testCacheRoundTripAndInvalidation() {
        let cache = SearchCredentialCache.shared
        let account = "SearchCredentialCacheTests.roundTrip"
        defer { cache.invalidate(account) }

        XCTAssertNil(cache.cachedValue(for: account), "nothing is cached yet")

        cache.store("value", for: account)
        XCTAssertEqual(cachedValue(cache.cachedValue(for: account)), "value")

        cache.store(nil, for: account)
        XCTAssertNil(cachedValue(cache.cachedValue(for: account)), "a nil store is a cached absence")

        cache.invalidate(account)
        XCTAssertNil(cache.cachedValue(for: account), "invalidate forgets the entry")
    }

    func testLookupSynchronouslyReportsNotFound() async throws {
        let manager = KeychainManager.shared
        let account = "SearchCredentialCacheTests.notFound"
        try? await manager.delete(for: account)
        XCTAssertEqual(manager.lookupSynchronously(for: account), .notFound)
    }

    func testLookupSynchronouslyReadsStoredValue() async throws {
        let manager = KeychainManager.shared
        let account = "SearchCredentialCacheTests.stored"
        try? await manager.delete(for: account)
        try await manager.store(secret: "abc", for: account)
        XCTAssertEqual(manager.lookupSynchronously(for: account), .value("abc"))
        try? await manager.delete(for: account)
    }
}
