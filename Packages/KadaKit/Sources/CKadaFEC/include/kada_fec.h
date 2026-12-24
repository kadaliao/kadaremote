#pragma once
#include <stddef.h>
#include <stdint.h>

// Systematic Reed–Solomon erasure code over GF(2^8) with a Cauchy matrix.
// k data shards + m parity shards, k <= 128, m <= 64, all `len` bytes long.
// Any k of the k+m shards rebuild the data.

#ifdef __cplusplus
extern "C" {
#endif

/// `data` is k contiguous shards, `parity` receives m contiguous shards.
void kada_fec_encode(const uint8_t *data, int k, uint8_t *parity, int m, size_t len);

/// `data` holds k contiguous shards and `parity` m contiguous shards;
/// `have[i]` is non-zero when shard i (data first, then parity) arrived.
/// Missing data shards are rebuilt in place. `parity` is used as scratch.
/// Returns 0 on success, -1 when too few shards arrived.
int kada_fec_decode(uint8_t *data, int k, uint8_t *parity, int m, size_t len, const uint8_t *have);

#ifdef __cplusplus
}
#endif
