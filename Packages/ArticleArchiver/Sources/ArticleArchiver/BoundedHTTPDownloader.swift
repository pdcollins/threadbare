import Foundation
import os

/// Streams HTTP responses in full `URLSession` data chunks (16–64 KB) off-actor while strictly
/// enforcing a maximum byte cap and cancelling the underlying `URLSessionDataTask` immediately
/// on either cap overflow or Swift `Task` cancellation.
enum BoundedHTTPDownloader {
    static func fetch(
        using session: URLSession,
        request: URLRequest,
        maxBytes: Int64
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let delegate = ChunkedReceiver(maxBytes: maxBytes)
        let dataTask = session.dataTask(with: request)
        dataTask.delegate = delegate

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                if Task.isCancelled {
                    dataTask.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                delegate.start(task: dataTask, continuation: continuation)
            }
        } onCancel: {
            delegate.markCancelled()
            dataTask.cancel()
            delegate.finish(with: .failure(CancellationError()))
        }
    }
}

private final class ChunkedReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        var response: URLResponse?
        var buffer = Data()
        var finished = false
        var overflowed = false
        var cancelled = false
    }

    private let maxBytes: Int64
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    init(maxBytes: Int64) {
        self.maxBytes = maxBytes
    }

    func markCancelled() {
        state.withLock { $0.cancelled = true }
    }

    func start(task: URLSessionDataTask, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
        let alreadyFinished = state.withLock { current -> Bool in
            if current.finished { return true }
            current.continuation = continuation
            return false
        }
        if alreadyFinished {
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        task.resume()
    }

    func finish(with result: Result<(Data, URLResponse), Error>) {
        let pending = state.withLock { current -> CheckedContinuation<(Data, URLResponse), Error>? in
            guard !current.finished else { return nil }
            current.finished = true
            let cont = current.continuation
            current.continuation = nil
            return cont
        }
        pending?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse,
           http.expectedContentLength > 0,
           http.expectedContentLength > maxBytes {
            state.withLock { $0.overflowed = true }
            completionHandler(.cancel)
            finish(with: .failure(URLError(.dataLengthExceedsMaximum)))
            return
        }
        state.withLock { current in
            current.response = response
            current.buffer.removeAll(keepingCapacity: true)
            if let http = response as? HTTPURLResponse, http.expectedContentLength > 0 {
                current.buffer.reserveCapacity(Int(min(http.expectedContentLength, 2_097_152)))
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = state.withLock { current -> Bool in
            guard !current.finished else { return false }
            if Int64(current.buffer.count) + Int64(data.count) > maxBytes {
                current.overflowed = true
                return true
            }
            current.buffer.append(data)
            return false
        }
        if exceeded {
            dataTask.cancel()
            finish(with: .failure(URLError(.dataLengthExceedsMaximum)))
        }
    }

    private struct CompletionSnapshot {
        let continuation: CheckedContinuation<(Data, URLResponse), Error>?
        let buffer: Data
        let response: URLResponse?
        let overflowed: Bool
        let cancelled: Bool
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let snapshot = state.withLock { current -> CompletionSnapshot in
            guard !current.finished else {
                return CompletionSnapshot(
                    continuation: nil,
                    buffer: Data(),
                    response: nil,
                    overflowed: current.overflowed,
                    cancelled: current.cancelled
                )
            }
            current.finished = true
            let cont = current.continuation
            current.continuation = nil
            return CompletionSnapshot(
                continuation: cont,
                buffer: current.buffer,
                response: current.response ?? task.response,
                overflowed: current.overflowed,
                cancelled: current.cancelled
            )
        }
        guard let continuation = snapshot.continuation else { return }
        if snapshot.cancelled {
            continuation.resume(throwing: CancellationError())
        } else if snapshot.overflowed {
            continuation.resume(throwing: URLError(.dataLengthExceedsMaximum))
        } else if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled && snapshot.cancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                continuation.resume(throwing: error)
            }
        } else if let response = snapshot.response {
            continuation.resume(returning: (snapshot.buffer, response))
        } else {
            continuation.resume(throwing: URLError(.badServerResponse))
        }
    }
}
