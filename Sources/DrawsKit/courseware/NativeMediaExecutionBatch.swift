import Foundation

/// OS completion aggregation only. All callbacks belong to the caller's serial
/// player queue. Core still owns command generation and media/document ACKs.
final class NativeMediaExecutionBatch {
    private var pending: Int
    private var completed: Set<Int> = []
    private var failure: Error?
    private var completion: ((Result<Void,Error>) -> Void)?
    init(count: Int, completion: @escaping (Result<Void,Error>) -> Void) {
        pending = count; self.completion = completion
        if count == 0 { self.completion = nil; completion(.success(())) }
    }
    func finish(_ index: Int, _ result: Result<Void,Error>) {
        guard completion != nil, completed.insert(index).inserted else { return }
        if case .failure(let error) = result, failure == nil { failure = error }
        pending -= 1
        guard pending == 0, let completion else { return }
        self.completion = nil
        if let failure { completion(.failure(failure)) } else { completion(.success(())) }
    }
}
