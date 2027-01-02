// Forked from idevice's ffi/src/pairable_host.rs with the mDNS advertising moved
// to the Swift side (NetService) to avoid the iOS multicast entitlement.
#ifndef STIKPAIR_H
#define STIKPAIR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Exclusive, fixed localhost UDP responder. Only stop a successful start.
// Start status: 0 started, 1 address in use, 2 unavailable.
typedef struct {
    uint32_t received, sessions, tcp, udp, sent, rejected, retries, failed;
} LCEMStats;
int32_t lc_em_start(void);
LCEMStats lc_em_stop(void);

// Diagnostic only. Nonnegative result = profile count. One expiry per embedded profile. 0 = unknown, -1 = ambiguous.
uint64_t stikpair_profile_generation(void);
void stikpair_cancel_profile_check(void);
typedef struct {
    int64_t expires;
    uint32_t total, expired, repeated, remaining;
    int64_t earliest, latest;
    uint32_t template_valid, embedded_copy, matching_entitlements, common_certificate;
} StikPairProfileSummary;
int32_t stikpair_profile_summary(uint32_t ipv4_host_order, uint16_t port,
    const uint8_t *data, size_t len, const uint8_t *templates, size_t templates_len,
    StikPairProfileSummary *expiries, size_t count, uint64_t generation);

typedef void (*StikPairReadyCb)(void *ctx,
                                const char *service_id,
                                uint16_t port,
                                const char *const *txt_keys,
                                const char *const *txt_vals,
                                size_t txt_count);

typedef void (*StikPairPinCb)(const char *pin, void *ctx);
typedef void (*StikPairAppleTvPinCb)(void *ctx);

typedef struct StikPairAppleTvSession StikPairAppleTvSession;

typedef struct {
    char *error;
    char *device_name;
    char *device_model;
    char *device_udid;
    char *pairing_file_path;
    char *host_alt_irk_hex;
} StikPairResult;

int32_t stikpair_run_host(const char *bind_addr,
                          uint16_t port,
                          const char *name,
                          const char *model,
                          const char *out_path,
                          StikPairReadyCb ready_cb,
                          StikPairPinCb pin_cb,
                          void *ctx,
                          StikPairResult *out);

void stikpair_cancel_host(void);

StikPairAppleTvSession *stikpair_apple_tv_session_new(void);

int32_t stikpair_apple_tv_session_run(StikPairAppleTvSession *session,
                                      const char *host,
                                      uint16_t port,
                                      const char *name,
                                      const char *out_path,
                                      StikPairAppleTvPinCb pin_cb,
                                      void *ctx,
                                      StikPairResult *out);

int32_t stikpair_apple_tv_session_submit_pin(StikPairAppleTvSession *session,
                                             const char *pin);

void stikpair_apple_tv_session_cancel(StikPairAppleTvSession *session);
void stikpair_apple_tv_session_free(StikPairAppleTvSession *session);

void stikpair_result_free(StikPairResult *r);

#ifdef __cplusplus
}
#endif

#endif // STIKPAIR_H
