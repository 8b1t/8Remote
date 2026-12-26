#ifndef EIGHTREMOTE_CORE_H
#define EIGHTREMOTE_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    ER_GUARD_OK = 0,
    ER_GUARD_INVALID_ARGUMENT = -1,
    ER_GUARD_INACTIVE = -2,
    ER_GUARD_INVALID_MESSAGE = -3,
    ER_GUARD_INVALID_SEQUENCE = -4,
    ER_GUARD_INTERNAL_ERROR = -5
};

/* Caller owns the handle. Call free once, after all calls have completed. */
void *er_guard_new(void);
void er_guard_free(void *guard);

/* Begins an authenticated session and clears validation state. Returns 0 on failure. */
uint64_t er_guard_begin(void *guard);

/* Ends the session and clears validation state. A null handle is allowed.
 * The caller is responsible for releasing any keys/buttons posted to the OS. */
void er_guard_end(void *guard);

/* Bytes are borrowed and must remain readable/unchanged during this call.
 * Pass a live handle from er_guard_new or NULL. Success returns ER_GUARD_OK.
 * Callers must serialize session transitions with actual OS input execution. */
int32_t er_guard_validate_json(void *guard, const uint8_t *bytes, size_t length);

/* The same for input that came in a datagram. Its number is not compared with the ordered
 * count, which stays as it is; only move, relativeMove and scroll are accepted. */
int32_t er_guard_validate_unordered_json(void *guard, const uint8_t *bytes, size_t length);

uint32_t er_protocol_version(void);

/* Computes systematic Cauchy RS-FEC parity shards over GF(2^8) (poly 0x11d, generator 2).
 * payload and parity_out must be non-null, non-overlapping, and valid for payload_len and
 * parity_out_len bytes respectively. Returns ER_GUARD_OK on success. */
int32_t er_rs_encode_parity(
    const uint8_t *payload,
    size_t payload_len,
    size_t shard_len,
    size_t parity_count,
    uint8_t *parity_out,
    size_t parity_out_len
);

#ifdef __cplusplus
}
#endif

#endif
