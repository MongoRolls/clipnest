import Foundation

enum BackgroundWork {
    typealias Reply<Value> = @MainActor (Result<Value, Error>) -> Void

    static func run<Value>(on queue: DispatchQueue, _ work: @escaping () throws -> Value, reply: @escaping Reply<Value>) {
        queue.async {
            let result = autoreleasepool { Result { try work() } }
            DispatchQueue.main.async { reply(result) }
        }
    }
}
