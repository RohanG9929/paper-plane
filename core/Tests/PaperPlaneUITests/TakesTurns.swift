import Foundation
import os
import Testing

/// Swift Testing starts every test at once. Hundreds together, dozens of them converting video,
/// starve each other on GitHub's three-core runners until some step takes longer than any
/// reasonable limit. Tests with this trait run a few at a time, one for each core. (The core tests
/// have the same.)
///
/// Not with `.timeLimit`, which counts the wait for a turn too. The workflow's own limit ends a hang.
struct TakesTurns: SuiteTrait, TestTrait, TestScoping {
    private static let turns = Turns(max(ProcessInfo.processInfo.activeProcessorCount, 2))

    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        // Each case waits its turn. A suite, or a test with several, only holds them.
        guard testCase != nil else { return try await function() }
        await Self.turns.take()
        defer { Self.turns.giveBack() }
        try await function()
    }
}

extension Trait where Self == TakesTurns {
    /// Heavy work, such as converting video: a few run at a time.
    static var takesTurns: Self { TakesTurns() }
}

private final class Turns: Sendable {
    private struct State {
        var free: Int
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(_ count: Int) {
        state = OSAllocatedUnfairLock(initialState: State(free: count))
    }

    func take() async {
        await withCheckedContinuation { continuation in
            let isFree = state.withLock { state in
                guard state.free > 0 else {
                    state.waiting.append(continuation)
                    return false
                }
                state.free -= 1
                return true
            }
            if isFree {
                continuation.resume()
            }
        }
    }

    func giveBack() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiting.isEmpty else {
                state.free += 1
                return nil
            }
            return state.waiting.removeFirst()
        }
        next?.resume()
    }
}
