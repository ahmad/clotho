import ClothoZstd
import Foundation

/// Bounded RFC 8878 zstd decompressor backed by the offline pure-C `ClothoZstd` target.
///
/// Enforces streaming `ZSTD_DStream` decompression with `windowLogMax <= 24` (16 MiB) and a strict
/// output cap (default `16 MiB`), rejecting zip bombs, unknown-size bombs, corrupt frames, truncated
/// streams, and trailing garbage without allocating past `maxBytes`.
public enum ZstdDecoder {
    /// Default output limit (`16 MiB`, matching `ClothodBackend.maxFrame` / `docs/security.md`).
    public static let defaultMaxBytes = 16 * 1024 * 1024

    public enum Error: Swift.Error, LocalizedError, Equatable, Sendable {
        case emptyInput
        case outputExceedsLimit(maxBytes: Int)
        case corruptFrame
        case truncatedFrame
        case trailingData
        case allocationFailed

        public var errorDescription: String? {
            switch self {
            case .emptyInput: return "zstd payload is empty"
            case .outputExceedsLimit(let max): return "zstd output exceeds \(max) byte limit"
            case .corruptFrame: return "zstd frame is corrupt"
            case .truncatedFrame: return "zstd frame is truncated"
            case .trailingData: return "zstd payload has unexpected trailing data"
            case .allocationFailed: return "zstd decoder allocation failed"
            }
        }
    }

    /// Decompresses a single RFC 8878 zstd frame into at most `maxBytes` bytes.
    public static func decompress(_ data: Data, maxBytes: Int = defaultMaxBytes) throws -> Data {
        guard !data.isEmpty else { throw Error.emptyInput }
        guard maxBytes >= 0 else { throw Error.outputExceedsLimit(maxBytes: maxBytes) }

        var outPtr: UnsafeMutablePointer<UInt8>?
        var outSize: Int = 0
        let status: Int32 = data.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            return clotho_zstd_decompress(base, raw.count, maxBytes, &outPtr, &outSize)
        }

        switch Int(status) {
        case CLOTHO_ZSTD_OK:
            guard let ptr = outPtr, outSize > 0 else {
                clotho_zstd_free(outPtr)
                return Data()
            }
            return Data(bytesNoCopy: ptr, count: outSize, deallocator: .custom { buffer, _ in
                clotho_zstd_free(buffer.assumingMemoryBound(to: UInt8.self))
            })
        case CLOTHO_ZSTD_ERR_EMPTY:
            throw Error.emptyInput
        case CLOTHO_ZSTD_ERR_TOO_LARGE:
            throw Error.outputExceedsLimit(maxBytes: maxBytes)
        case CLOTHO_ZSTD_ERR_TRUNCATED:
            throw Error.truncatedFrame
        case CLOTHO_ZSTD_ERR_TRAILING_DATA:
            throw Error.trailingData
        case CLOTHO_ZSTD_ERR_ALLOC:
            throw Error.allocationFailed
        default:
            throw Error.corruptFrame
        }
    }
}
