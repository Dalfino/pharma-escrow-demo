// Host-compiled cross-check of the firmware's device-digest layout and low-s
// normalization — the exact byte paths the ESP32 and the contract share.
// Compiled and compared against eth_abi + hashlib by
// scripts/verify_firmware_digest.py (CI step). Build:
//   gcc digest_selftest.c -O2 -Wall -lcrypto -o digest_selftest
#include <stdio.h>
#include <string.h>
#include <openssl/sha.h>
#include "../esp32-atecc608/src/digest.h"

static void hexout(const uint8_t *b, int n, char *o) {
  for (int i = 0; i < n; i++) sprintf(o + 2 * i, "%02x", b[i]);
}

static void vector(const char *name, const char *sensor_hex, int32_t temp,
                   uint64_t ts, uint64_t index, const uint8_t sig_in[64]) {
  uint8_t sensor[20], buf[128], digest[32], sig[64];
  if (sensor_hex[0] == '0' && sensor_hex[1] == 'x') sensor_hex += 2;
  for (int i = 0; i < 20; i++) sscanf(sensor_hex + 2 * i, "%2hhx", &sensor[i]);
  build_digest_buffer(sensor, temp, ts, index, buf);
  SHA256(buf, 128, digest);
  if (sig_in) { memcpy(sig, sig_in, 64); normalize_low_s(sig); }
  char hx[257] = {0};
  hexout(digest, 32, hx);
  printf("%s digest=%s", name, hx);
  if (sig_in) {
    char sx[129] = {0};
    hexout(sig, 64, sx);
    printf(" sig=%s", sx);
  }
  printf("\n");
}

int main(void) {
  // fixed vectors; Python mirrors these in scripts/verify_firmware_digest.py
  vector("v0", "0x534b09144891E31E2F5dC0993430bE9930B99Db7", 4300, 1765700000, 12, NULL);
  vector("v1", "0x81dfbBaa63C26E486d0DE58fC055A6785e096A74", -1500, 0, 0, NULL); // negative temp
  vector("v2", "0xD695854a6fb5Ed5629b437CA3956e8fE52B6Bf6e", 0, 18446744073709551615ULL, 18446744073709551615ULL, NULL);
  // low-s: an s above N/2 must be folded to N - s
  uint8_t high_s[64] = {0};
  memset(high_s, 0, 32);                       // r = 0 (unused here)
  // s = N - 5: in range, above N/2 → folds to 5
  static const uint8_t s_nm5[32] = {0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xbc, 0xe6, 0xfa, 0xad, 0xa7, 0x17, 0x9e, 0x84, 0xf3, 0xb9, 0xca, 0xc2, 0xfc, 0x63, 0x25, 0x4c};
  memcpy(high_s + 32, s_nm5, 32);
  vector("low_s", "0x534b09144891E31E2F5dC0993430bE9930B99Db7", 4300, 1765700000, 12, high_s);
  // already-low s must pass through untouched
  uint8_t low_s_in[64] = {0};
  low_s_in[63] = 0x01;                         // s = 1
  vector("passthrough", "0x534b09144891E31E2F5dC0993430bE9930B99Db7", 4300, 1765700000, 12, low_s_in);
  return 0;
}
