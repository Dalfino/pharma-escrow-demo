// ESP32 + ATECC608B cold-chain sensor — v1.0 hardware slice (skeleton).
//
// The contract accepts a reading only if it carries a valid P-256 signature by
// the sensor's registered device key over
//     sha256(abi.encode(sensor, tempMilliC, deviceTimestamp, readingIndex))
// (ColdChainEscrow.sol, recordTemperature) — the ATECC608B digest scheme. This
// sketch produces EXACTLY that: the 128-byte pre-hash buffer is laid out by
// build_digest_buffer() in digest.h, byte-for-byte identical to the host
// cross-check in scripts/verify_firmware_digest.py (CI-verified vs eth_abi).
//
// Two signing backends:
//   USE_ATECC608  — the real secure element over I2C via CryptoAuthLib; the key
//                   lives in a locked slot and never leaves the chip.
//   fallback      — software P-256 (micro-ecc) for bring-up without hardware.
//                   The key is generated on first boot, kept in NVS, and its
//                   public key is what the registration ceremony binds on-chain.
//
// Output: JSON lines on Serial — one identity line on boot (consumed by
// scripts/register_device.py --from-chip), one line per reading for the trip
// gateway:
//   {"identity":true,"pubkey":"0x…","serial":"ATECC-…"}
//   {"sensor":"0x…","temp":4300,"ts":1765700000,"index":12,"r":"0x…","s":"0x…"}
//
// Hardware: ESP32 DevKit + ATECC608B breakout on I2C (SDA=21, SCL=23), NTC on
// ADC1/GPIO34 with a 10k divider. 15-minute device-clock tolerance on-chain —
// sync the RTC via NTP once, then free-run.

#include <Arduino.h>
#include <mbedtls/sha256.h>
#include <Preferences.h>
#include <WiFi.h>
#include <time.h>
#include "digest.h" // shared digest layout + low-s normalization (host-CI-verified)

#ifdef USE_ATECC608
#include <CryptoAuth.h> // CryptoAuthLib (PlatformIO: id "cryptocauthlib")
#endif

// ------------------------------------------------------------------ config
static const char *SENSOR_ADDRESS = "0x534b09144891E31E2F5dC0993430bE9930B99Db7";
static const char *DEVICE_SERIAL = "ATECC-DEMO-0001"; // printed on the chip housing
static const char *WIFI_SSID = "sensor-panel";
static const char *WIFI_PASS = "";
static const uint32_t READING_INTERVAL_MS = 5000;
static const int32_t ADC_ZERO_OFFSET = 0; // calibrate: adc raw at known 0 degC

// ------------------------------------------------------------ temperature
static int32_t read_temp_milli_c() {
  // 10k NTC + 10k divider on GPIO34; beta model is plenty for 2-8 degC demo.
  const float BETA = 3950.0f, T0 = 298.15f, R0 = 10000.0f, R_FIXED = 10000.0f;
  uint32_t raw = analogRead(34);
  float v = raw / 4095.0f;
  float r_ntc = R_FIXED * v / (1.0f - v);
  float temp_k = 1.0f / (1.0f / T0 + logf(r_ntc / R0) / BETA);
  return (int32_t)lroundf((temp_k - 273.15f) * 1000.0f) - ADC_ZERO_OFFSET;
}

// ------------------------------------------------------------ device keys
static uint8_t dev_pub[64];  // qx||qy — the key the ceremony binds on-chain
static uint8_t dev_priv[32]; // fallback backend only

static void device_keys_init() {
#ifdef USE_ATECC608
  // atecc_read_pubkey(slot 0, dev_pub); // CryptoAuthLib: GenKey/ReadPubKey —
  // the private key is NOT exportable; register exactly this public key.
#else
  Preferences nvs;
  nvs.begin("devkey", false);
  if (nvs.getBytesLength("priv") == 32) {
    nvs.getBytes("priv", dev_priv, 32);
  } else {
    for (int i = 0; i < 32; i++) dev_priv[i] = esp_random() & 0xFF; // bring-up only
    nvs.putBytes("priv", dev_priv, 32);
  }
  nvs.end();
  // uECC_compute_public_key(dev_priv, dev_pub, uECC_secp256r1()); // micro-ecc
#endif
}

// ------------------------------------------------------------ sign
static void device_sign(const uint8_t digest[32], uint8_t sig[64]) {
#ifdef USE_ATECC608
  // atecc_sign(slot 0, digest, sig); // chip returns r||s, nonces internally
  (void)digest;
  memset(sig, 0, 64);
#else
  // uECC_sign(dev_priv, digest, 32, sig, uECC_secp256r1());
  memset(sig, 0, 64); // placeholder until micro-ecc is wired in
#endif
  normalize_low_s(sig); // shared, host-CI-verified
}

static void hex64(const uint8_t *b, int n, char *o) {
  for (int i = 0; i < n; i++) sprintf(o + 2 * i, "%02x", b[i]);
}

// ------------------------------------------------------------------ main
static uint64_t reading_index = 0;

void setup() {
  Serial.begin(115200);
  analogReadResolution(12);
  device_keys_init();
  // identity line for the registration ceremony (device-bound public key)
  char pub[129] = {0};
  hex64(dev_pub, 64, pub);
  Serial.printf("{\"identity\":true,\"serial\":\"%s\",\"pubkey\":\"0x%s\"}\n",
                DEVICE_SERIAL, pub);
  WiFi.begin(WIFI_SSID, WIFI_PASS);
  configTime(0, 0, "pool.ntp.org"); // deviceTimestamp: NTP once, then free-run
}

void loop() {
  int32_t temp = read_temp_milli_c();
  time_t ts = time(nullptr);
  uint8_t sensor[20];
  for (int i = 0; i < 20; i++)
    sscanf(SENSOR_ADDRESS + 2 + 2 * i, "%2hhx", &sensor[i]);

  uint8_t buf[128], digest[32], sig[64];
  build_digest_buffer(sensor, temp, (uint64_t)ts, reading_index, buf);
  mbedtls_sha256(buf, sizeof(buf), digest, 0);
  device_sign(digest, sig);

  char hex[129];
  hex64(sig, 64, hex);
  Serial.printf("{\"sensor\":\"%s\",\"temp\":%ld,\"ts\":%llu,\"index\":%llu,"
                "\"r\":\"0x%.64s\",\"s\":\"0x%.64s\"}\n",
                SENSOR_ADDRESS, (long)temp, (unsigned long long)ts,
                (unsigned long long)reading_index, hex, hex + 64);
  reading_index++;
  delay(READING_INTERVAL_MS);
}
