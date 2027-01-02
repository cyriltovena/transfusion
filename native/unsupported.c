// Cross-platform hosts can use the same event loop without a macOS SDK.
#include "control.h"
#include <stddef.h>

TFFlow tf_load(void) { return (TFFlow){.code = 19, .percent = 101}; }
void tf_store(const TFFlow *flow) {}
double tf_uptime(void) { return 0; }
bool tf_begin(const TFFlow *flow, const uint8_t *p, size_t n) { return false; }
void tf_check(uint64_t id) {}
bool tf_retry(uint64_t id) { return false; }
bool tf_start(const TFFlow *flow) { return false; }
void tf_fixture(uint64_t id, const uint8_t *body, size_t len) {}
uint64_t tf_size(uint64_t id, uint64_t field) { return 0; }
bool tf_read(uint64_t id, uint64_t field, uint8_t *out, size_t size) { return false; }
void tf_resolve(const TFFlow *next, const uint8_t *p, size_t n, const uint8_t *cache, size_t len) {}
bool tf_install(uint64_t id) { return false; }
bool tf_approve_sparkle(uint64_t id) { return false; }
bool tf_finish_quit(uint64_t id) { return false; }
uint64_t tf_realpath(const uint8_t *p, size_t n, uint8_t *out, size_t cap) { return 0; }
uint64_t tf_path_kind(const uint8_t *p, size_t n) { return 3; }
uint64_t tf_metadata(const uint8_t *p, size_t n, bool plist, uint8_t *out, size_t cap) { return 0; }
