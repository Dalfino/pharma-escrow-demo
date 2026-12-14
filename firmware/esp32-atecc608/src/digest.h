// Pure device-key digest + low-s normalization — single source of truth.
//
// Included by BOTH the ESP32 sketch (src/main.cpp) and the host cross-check
// (host_tests/digest_selftest.c, compiled and run in CI) so the firmware byte
// layout can never drift from the contract's scheme:
//     sha256(abi.encode(sensor, tempMilliC, deviceTimestamp, readingIndex))
// ColdChainEscrow.sol recordTemperature recomputes exactly this digest.
//
// The SHA-256 itself is caller-supplied (mbedtls on device, OpenSSL on host);
// everything that must match byte-for-byte lives here.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// abi.encode(address, int256, uint64, uint256) — four 32-byte big-endian words.
static void build_digest_buffer(const uint8_t sensor[20], int32_t temp_milli_c,
                                uint64_t device_ts, uint64_t reading_index,
                                uint8_t out[128]) {
  memset(out, 0, 128);
  // word 0: address, left-padded to 32 bytes
  memcpy(out + 12, sensor, 20);
  // word 1: tempMilliC as int256 — full two's-complement 32-byte word
  uint32_t t = (uint32_t)temp_milli_c;
  memset(out + 32, temp_milli_c < 0 ? 0xFF : 0x00, 28); // sign extension
  out[32 + 28] = (uint8_t)(t >> 24) & 0xFF;
  out[32 + 29] = (uint8_t)(t >> 16) & 0xFF;
  out[32 + 30] = (uint8_t)(t >> 8) & 0xFF;
  out[32 + 31] = (uint8_t)t & 0xFF;
  // word 2: uint64 device timestamp, left-padded to 32 bytes
  for (int i = 0; i < 8; i++)
    out[64 + 24 + i] = (uint8_t)(device_ts >> (56 - 8 * i)) & 0xFF;
  // word 3: reading index (uint256)
  for (int i = 0; i < 8; i++)
    out[96 + 24 + i] = (uint8_t)(reading_index >> (56 - 8 * i)) & 0xFF;
}

// The contract rejects s > N/2 (P256.verify with low-s enforced). Exact
// byte-wise arithmetic over the secp256r1 order N — no approximations.
static const uint8_t SECP256R1_N[32] = {
  0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF,
  0xFF, 0xFF, 0xFF, 0xFF, 0xBC, 0xE6, 0xFA, 0xAD, 0xA7, 0x17, 0x9E, 0x84,
  0xF3, 0xB9, 0xCA, 0xC2, 0xFC, 0x63, 0x25, 0x51};

static void normalize_low_s(uint8_t sig[64]) {
  uint8_t *s = sig + 32;
  // doubled = 2s as a 33-byte number, big-endian
  uint8_t doubled[33] = {0};
  uint8_t carry = 0;
  for (int i = 31; i >= 0; i--) {
    uint16_t d = (uint16_t)(s[i] << 1) + carry;
    doubled[i + 1] = (uint8_t)(d & 0xFF);
    carry = (uint8_t)(d >> 8);
  }
  doubled[0] = carry;
  // s > N/2  <=>  2s > N  (33-byte compare, N left-padded with 0x00)
  bool gt = false;
  for (int i = 0; i < 33; i++) {
    uint8_t nb = (i == 0) ? 0 : SECP256R1_N[i - 1];
    if (doubled[i] != nb) { gt = doubled[i] > nb; break; }
  }
  if (gt) { // s = N - s, byte-wise borrow
    uint8_t borrow = 0;
    for (int i = 31; i >= 0; i--) {
      int16_t d = (int16_t)SECP256R1_N[i] - s[i] - borrow;
      s[i] = (uint8_t)(d & 0xFF);
      borrow = d < 0 ? 1 : 0;
    }
  }
}
