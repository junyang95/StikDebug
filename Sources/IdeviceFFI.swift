import Foundation
@_implementationOnly import idevice

enum IdeviceFFI {

    static func consume(_ pointer: UnsafeMutablePointer<IdeviceFfiError>?,
                        fallback: String) -> StikJITError {
        guard let pointer else { return .device(code: -1, subCode: 0, message: fallback) }
        // A Socket(Os ...) detail alone cannot identify which service failed.
        defer { idevice_error_free(pointer) }
        let detail = pointer.pointee.message.flatMap { String(validatingCString: $0) } ?? ""
        let message = detail.isEmpty || detail == fallback ? fallback : "\(fallback) — \(detail)"
        return .device(
            code: pointer.pointee.code,
            subCode: pointer.pointee.sub_code,
            message: message)
    }

    static func check(_ fallback: String,
                      _ call: () -> UnsafeMutablePointer<IdeviceFfiError>?) throws {
        if let error = call() { throw consume(error, fallback: fallback) }
    }
}
