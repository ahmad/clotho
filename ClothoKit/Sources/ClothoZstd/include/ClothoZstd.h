#ifndef CLOTHO_ZSTD_H
#define CLOTHO_ZSTD_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    CLOTHO_ZSTD_OK = 0,
    CLOTHO_ZSTD_ERR_EMPTY = 1,
    CLOTHO_ZSTD_ERR_TOO_LARGE = 2,
    CLOTHO_ZSTD_ERR_CORRUPT = 3,
    CLOTHO_ZSTD_ERR_TRUNCATED = 4,
    CLOTHO_ZSTD_ERR_TRAILING_DATA = 5,
    CLOTHO_ZSTD_ERR_ALLOC = 6
};

/// Bounded streaming RFC 8878 zstd decompression enforcing `windowLogMax <= 24` (16 MiB)
/// and strict output cap `<= max_output_size`. Rejects empty, truncated, corrupt,
/// trailing-garbage, and over-limit payloads without allocating past `max_output_size`.
///
/// On `CLOTHO_ZSTD_OK`, the caller owns `*out_buf` (which may be NULL when `*out_size == 0`)
/// and must release it with `clotho_zstd_free`.
int clotho_zstd_decompress(
    const uint8_t * _Nullable src,
    size_t src_size,
    size_t max_output_size,
    uint8_t * _Nullable * _Nonnull out_buf,
    size_t * _Nonnull out_size
);

/// Frees a buffer returned by `clotho_zstd_decompress`.
void clotho_zstd_free(uint8_t * _Nullable buf);

#ifdef __cplusplus
}
#endif

#endif /* CLOTHO_ZSTD_H */
