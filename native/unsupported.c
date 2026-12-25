// Cross-platform hosts can use the same event loop without a macOS SDK.
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

uint64_t tf_create(const uint8_t *p, size_t n) { return 0; }
bool tf_automatic(uint64_t id, bool enabled, bool busy) { return false; }
uint64_t tf_simulate(const uint8_t *p, size_t n, uint64_t http, const uint8_t *body, size_t len,
                     uint64_t source, uint64_t failure, uint64_t retry) { return 0; }
uint64_t tf_check(const uint8_t *p, size_t n) { return 0; }
bool tf_start(uint64_t id) { return false; }
uint64_t tf_fixture(const uint8_t *p, size_t n, uint64_t http, const uint8_t *body, size_t len) { return 0; }
uint64_t tf_state(uint64_t id) { return 19; }
uint64_t tf_source(uint64_t id) { return 0; }
uint64_t tf_http(uint64_t id) { return 0; }
uint64_t tf_retry_after(uint64_t id) { return 0; }
uint64_t tf_progress(uint64_t id) { return 101; }
uint64_t tf_size(uint64_t id, bool installed) { return 0; }
bool tf_read(uint64_t id, bool installed, uint8_t *out, size_t size) { return false; }
void tf_resolve(uint64_t id, const uint8_t *p, size_t n, bool valid, const uint8_t *cache, size_t len) {}
bool tf_install(uint64_t id) { return false; }
uint64_t tf_restart(uint64_t id, bool busy) { return 0; }
bool tf_finish_quit(uint64_t request, bool approved) { return false; }
bool tf_cancel(uint64_t id) { return false; }
