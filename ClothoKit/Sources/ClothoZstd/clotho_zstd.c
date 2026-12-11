#include "include/ClothoZstd.h"
#include "zstd.h"

#include <limits.h>
#include <stdlib.h>

/* 16 MiB maximum window log, matching clothod's MAX_FRAME / docs/security.md. */
#define CLOTHO_ZSTD_WINDOW_LOG_MAX 24

int clotho_zstd_decompress(
    const uint8_t * _Nullable src,
    size_t src_size,
    size_t max_output_size,
    uint8_t * _Nullable * _Nonnull out_buf,
    size_t * _Nonnull out_size
) {
    *out_buf = NULL;
    *out_size = 0;

    if (src == NULL || src_size == 0) {
        return CLOTHO_ZSTD_ERR_EMPTY;
    }

    unsigned long long frame_size = ZSTD_getFrameContentSize(src, src_size);
    if (frame_size == ZSTD_CONTENTSIZE_ERROR) {
        return CLOTHO_ZSTD_ERR_CORRUPT;
    }
    if (frame_size != ZSTD_CONTENTSIZE_UNKNOWN && frame_size > (unsigned long long)max_output_size) {
        return CLOTHO_ZSTD_ERR_TOO_LARGE;
    }

    ZSTD_DStream *dstream = ZSTD_createDStream();
    if (dstream == NULL) {
        return CLOTHO_ZSTD_ERR_ALLOC;
    }

    size_t param_ret = ZSTD_DCtx_setParameter(dstream, ZSTD_d_windowLogMax, CLOTHO_ZSTD_WINDOW_LOG_MAX);
    if (ZSTD_isError(param_ret)) {
        ZSTD_freeDStream(dstream);
        return CLOTHO_ZSTD_ERR_CORRUPT;
    }

    size_t cap = 0;
    if (frame_size != ZSTD_CONTENTSIZE_UNKNOWN) {
        cap = (size_t)frame_size;
    } else if (max_output_size > 0) {
        size_t hint = (src_size <= (SIZE_MAX / 4)) ? (src_size * 4) : max_output_size;
        if (hint < 4096) {
            hint = 4096;
        }
        cap = (hint > max_output_size) ? max_output_size : hint;
    }

    uint8_t *buf = NULL;
    if (cap > 0) {
        buf = (uint8_t *)malloc(cap);
        if (buf == NULL) {
            ZSTD_freeDStream(dstream);
            return CLOTHO_ZSTD_ERR_ALLOC;
        }
    }

    ZSTD_inBuffer input = { src, src_size, 0 };
    size_t written = 0;
    int frame_complete = 0;

    for (;;) {
        if (written < cap) {
            ZSTD_outBuffer output = { buf + written, cap - written, 0 };
            size_t prev_in = input.pos;
            size_t ret = ZSTD_decompressStream(dstream, &output, &input);
            if (ZSTD_isError(ret)) {
                free(buf);
                ZSTD_freeDStream(dstream);
                return CLOTHO_ZSTD_ERR_CORRUPT;
            }
            written += output.pos;
            if (ret == 0) {
                frame_complete = 1;
                break;
            }
            if (output.pos == 0 && input.pos == prev_in) {
                free(buf);
                ZSTD_freeDStream(dstream);
                return CLOTHO_ZSTD_ERR_TRUNCATED;
            }
        } else if (cap < max_output_size) {
            size_t new_cap = (cap == 0) ? 4096 : ((cap <= max_output_size / 2) ? (cap * 2) : max_output_size);
            if (new_cap > max_output_size) {
                new_cap = max_output_size;
            }
            uint8_t *grown = (uint8_t *)realloc(buf, new_cap);
            if (grown == NULL) {
                free(buf);
                ZSTD_freeDStream(dstream);
                return CLOTHO_ZSTD_ERR_ALLOC;
            }
            buf = grown;
            cap = new_cap;
        } else {
            /* At exact max_output_size: allow trailer/checksum verification, reject any extra output byte. */
            uint8_t probe[64];
            ZSTD_outBuffer output = { probe, sizeof(probe), 0 };
            size_t prev_in = input.pos;
            size_t ret = ZSTD_decompressStream(dstream, &output, &input);
            if (ZSTD_isError(ret)) {
                free(buf);
                ZSTD_freeDStream(dstream);
                return CLOTHO_ZSTD_ERR_CORRUPT;
            }
            if (output.pos > 0) {
                free(buf);
                ZSTD_freeDStream(dstream);
                return CLOTHO_ZSTD_ERR_TOO_LARGE;
            }
            if (ret == 0) {
                frame_complete = 1;
                break;
            }
            if (input.pos == prev_in) {
                free(buf);
                ZSTD_freeDStream(dstream);
                return CLOTHO_ZSTD_ERR_TRUNCATED;
            }
        }
    }

    ZSTD_freeDStream(dstream);

    if (!frame_complete) {
        free(buf);
        return CLOTHO_ZSTD_ERR_TRUNCATED;
    }

    if (input.pos < input.size) {
        free(buf);
        return CLOTHO_ZSTD_ERR_TRAILING_DATA;
    }

    if (written == 0) {
        free(buf);
        *out_buf = NULL;
        *out_size = 0;
        return CLOTHO_ZSTD_OK;
    }

    *out_buf = buf;
    *out_size = written;
    return CLOTHO_ZSTD_OK;
}

void clotho_zstd_free(uint8_t * _Nullable buf) {
    free(buf);
}
