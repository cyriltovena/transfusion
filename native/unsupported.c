// Cross-platform hosts can use the same event loop without a macOS SDK.
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

uint64_t tf_create(const uint8_t *p, size_t n) { return 0; }
bool tf_due(uint64_t id) { return false; }
bool tf_background(uint64_t id) { return false; }
void tf_manual(uint64_t id) {}
void tf_veto(uint64_t id) {}
void tf_tick(uint64_t id) {}
typedef struct {
    uint64_t now, seconds, deadline, reset;
    bool hasRetry, hasRemaining, exhausted;
} TFHeaders;
TFHeaders tf_headers(uint64_t id) { return (TFHeaders){0}; }
void tf_reject(uint64_t id, bool limited, uint64_t delay) {}
uint64_t tf_simulate(const uint8_t *p, size_t n, const void *plan, const uint8_t *body, size_t len) { return 0; }
uint64_t tf_check(const uint8_t *p, size_t n) { return 0; }
bool tf_start(uint64_t id, bool automatic) { return false; }
uint64_t tf_fixture(const uint8_t *p, size_t n, const void *plan, const uint8_t *body, size_t len) { return 0; }
uint64_t tf_state(uint64_t id) { return 19; }
uint64_t tf_source(uint64_t id) { return 0; }
uint64_t tf_http(uint64_t id) { return 0; }
uint64_t tf_retry_after(uint64_t id) { return 0; }
uint64_t tf_progress(uint64_t id) { return 101; }
uint64_t tf_size(uint64_t id, uint64_t field) { return 0; }
bool tf_read(uint64_t id, uint64_t field, uint8_t *out, size_t size) { return false; }
void tf_resolve(uint64_t id, const uint8_t *p, size_t n, bool valid, const uint8_t *cache, size_t len) {}
bool tf_install(uint64_t id) { return false; }
uint64_t tf_request_quit(uint64_t id) { return 0; }
bool tf_approve_sparkle(uint64_t id) { return false; }
bool tf_finish_quit(uint64_t request, bool approved) { return false; }
bool tf_cancel(uint64_t id) { return false; }
bool tf_cask(uint64_t id) { return false; }
void tf_inspected(uint64_t id, uint64_t result) {}
void tf_upgrade(uint64_t id, uint64_t result) {}
