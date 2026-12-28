import Testing
@testable import XToolSupport

struct SwiftBuildServiceProviderTests {
    @Test
    func serviceOutlivesAllButTheLastUser() async throws {
        // in its own process, since closing a service clears the caches that other tests are using
        await #expect(processExitsWith: .success) {
            let provider = SwiftBuildServiceProvider()
            let first = try await provider.acquire()
            let second = try await provider.acquire()
            #expect(first === second)

            // closing a service clears caches across the process, so it must survive other users leaving
            await provider.release()
            let third = try await provider.acquire()
            #expect(third === first)

            await provider.release()
            await provider.release()
            let fresh = try await provider.acquire()
            #expect(fresh !== first)
            await provider.release()
        }
    }
}
