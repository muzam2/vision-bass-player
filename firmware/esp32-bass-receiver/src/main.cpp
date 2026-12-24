// ESP32 subwoofer receiver for Bass Player (Apple Vision Pro).
//
// BLE GATT server receives 47-byte packets:
//   [0]    0xB5 magic
//   [1..2] uint16 LE sequence
//   [3..6] uint32 LE timestamp (ms since stream start)
//   [7..46] 20 × int16 LE mono samples at 1 kHz (20 ms of sub-bass, already low-passed)
//
// Samples go into a ring buffer, are upsampled ×8 to 8 kHz with linear interpolation and
// pushed out over I²S to a PCM5102A DAC (line out → subwoofer). Drift between the headset's
// audio clock and this crystal is absorbed by nudging the buffer level back to target.
//
// Two board targets (select in platformio.ini):
//   env:esp32dev   generic ESP32 + PCM5102A purple board
//                  BCK→GPIO26  LRCK→GPIO25  DIN→GPIO22  SCK→GND  XSMT→GPIO21  VIN→3V3
//                  Board jumpers: FLT=L, DEMP=L, XSMT=H(or GPIO), FMT=L (I²S)
//   env:esp32-a1s  AI-Thinker ESP32-A1S Audio Kit (ES8388 codec, 3.5 mm jack = line out)
//                  Nothing to wire; codec is on-board. PA (speaker amp) is left disabled.

#include <Arduino.h>
#include <NimBLEDevice.h>
#include <driver/i2s.h>
#include <math.h>
// Arduino core 3.3+ frees the Bluetooth controller's memory in initArduino() unless a BLE
// library registers itself through this header. NimBLE-Arduino 1.4.x predates that scheme, so
// the firmware registers instead; without it esp_bt_controller_init() returns
// ESP_ERR_INVALID_STATE and NimBLEDevice::init() aborts on every boot. Older cores lack the
// header and keep the memory through NimBLE's own btStarted() reference.
#if __has_include(<esp32-hal-alloc-ble-mem.h>)
#include <esp32-hal-alloc-ble-mem.h>
#endif
#ifdef BOARD_A1S
#include <Wire.h>
#endif

#ifndef CONFIG_BT_NIMBLE_MAX_CONNECTIONS
#define CONFIG_BT_NIMBLE_MAX_CONNECTIONS 2
#endif

// ---------- Pins ----------
#ifdef BOARD_A1S
static const int PIN_MCLK = 0;
static const int PIN_BCK  = 27;
static const int PIN_LRCK = 25;
static const int PIN_DIN  = 26;      // ESP32 → codec DSDIN
static const int PIN_I2C_SDA = 33;
static const int PIN_I2C_SCL = 32;
static const int PIN_PA_EN = 21;     // NS4150 speaker amp enable; keep LOW
static const uint8_t ES8388_ADDR = 0x10;
#else
static const int PIN_BCK  = 26;
static const int PIN_LRCK = 25;
static const int PIN_DIN  = 22;
static const int PIN_XSMT = 21;
#endif

// ---------- Stream constants ----------
static const uint32_t IN_RATE        = 1000;     // Hz, from the headset
#ifndef OUT_RATE
#define OUT_RATE 8000                            // Hz, to the DAC (PCM5102A minimum)
#endif
static_assert(OUT_RATE % IN_RATE == 0, "OUT_RATE must be an integer multiple of IN_RATE");
static const int      UPSAMPLE       = OUT_RATE / IN_RATE;
static const int      SAMPLES_PER_PKT = 20;
static const int      PKT_HEADER     = 7;
static const int      PKT_SIZE       = PKT_HEADER + SAMPLES_PER_PKT * 2;
static const uint8_t  PKT_MAGIC      = 0xB5;

// ---------- Buffering ----------
static const int      RING_SIZE               = 8192; // samples (8 s at 1 kHz); power of two
static const int      BASE_JITTER_MS          = 60;   // minimum buffer before playing
static const int      DRIFT_TOLERANCE         = 15;   // samples either side of target before nudging
static const int      FAST_RETARGET_THRESHOLD = 30;   // slew quickly when live delay changes

// ---------- GATT UUIDs (match BassLink.swift) ----------
static const char* SVC_UUID    = "7A3B0001-2C4D-4E5F-8A9B-0C1D2E3F4A5B";
static const char* AUDIO_UUID  = "7A3B0002-2C4D-4E5F-8A9B-0C1D2E3F4A5B";
static const char* CONFIG_UUID = "7A3B0003-2C4D-4E5F-8A9B-0C1D2E3F4A5B";
static const char* STATUS_UUID = "7A3B0004-2C4D-4E5F-8A9B-0C1D2E3F4A5B";

// ---------- Shared state (guarded by ringMux across Core 0 BLE and Core 1 audioTask) ----------
static portMUX_TYPE ringMux = portMUX_INITIALIZER_UNLOCKED;

static int16_t  ring[RING_SIZE];
static uint32_t ringHead = 0;
static uint32_t ringTail = 0;
static uint16_t activeDelayMs = 0;
static bool     activeMuted = false;
static bool     connected = false;
static uint16_t statDroppedPkts = 0;
static uint16_t statUnderruns = 0;
static uint16_t lastSeq = 0;
static bool     haveSeq = false;
static bool     needRebuffer = true;

// Per-connection config so a second connected device (Vision Pro + Apple TV) does not clobber
// the active device's delay or mute settings.
struct ConnConfig {
  uint16_t connHandle;
  uint16_t delayMs;
  bool muted;
  bool used;
};
static ConnConfig connConfigs[CONFIG_BT_NIMBLE_MAX_CONNECTIONS] = {};

static NimBLECharacteristic* statusChar = nullptr;
static TaskHandle_t loopTaskHandle = nullptr;
static volatile uint32_t evAudioStarts = 0;
static volatile uint32_t evAudioUnderruns = 0;

// Source arbitration: two devices (Vision Pro + Apple TV) may both be connected. The one that
// is currently sending audio owns the ring buffer; another sender takes over only once the
// current source has been silent for SOURCE_TIMEOUT_MS ("last one to press play wins").
static const uint32_t SOURCE_TIMEOUT_MS = 1500;
static uint16_t activeConn = BLE_HS_CONN_HANDLE_NONE;
static uint32_t lastAudioMs = 0;

static inline uint32_t ringFillLocked() { return (ringHead - ringTail) & (RING_SIZE - 1); }

static inline void ringPushLocked(int16_t s) {
  uint32_t next = (ringHead + 1) & (RING_SIZE - 1);
  if (next == ringTail) {                 // full: drop oldest so we stay near real time
    ringTail = (ringTail + 1) & (RING_SIZE - 1);
  }
  ring[ringHead] = s;
  ringHead = next;
}

static inline void ringResetLocked() {
  ringHead = 0;
  ringTail = 0;
  haveSeq = false;
  needRebuffer = true;
}

static void applyActiveConnConfigLocked(uint16_t handle) {
  for (int i = 0; i < CONFIG_BT_NIMBLE_MAX_CONNECTIONS; i++) {
    if (connConfigs[i].used && connConfigs[i].connHandle == handle) {
      activeDelayMs = connConfigs[i].delayMs;
      activeMuted = connConfigs[i].muted;
      return;
    }
  }
  activeDelayMs = 0;
  activeMuted = false;
}

static void setConnConfigLocked(uint16_t handle, uint16_t delayMs, bool mute) {
  int freeIdx = -1;
  for (int i = 0; i < CONFIG_BT_NIMBLE_MAX_CONNECTIONS; i++) {
    if (connConfigs[i].used && connConfigs[i].connHandle == handle) {
      connConfigs[i].delayMs = delayMs;
      connConfigs[i].muted = mute;
      if (handle == activeConn || activeConn == BLE_HS_CONN_HANDLE_NONE) {
        activeDelayMs = delayMs;
        activeMuted = mute;
      }
      return;
    }
    if (!connConfigs[i].used && freeIdx < 0) freeIdx = i;
  }
  if (freeIdx >= 0) {
    connConfigs[freeIdx] = {handle, delayMs, mute, true};
  }
  if (handle == activeConn || activeConn == BLE_HS_CONN_HANDLE_NONE) {
    activeDelayMs = delayMs;
    activeMuted = mute;
  }
}

static void clearConnConfigLocked(uint16_t handle) {
  for (int i = 0; i < CONFIG_BT_NIMBLE_MAX_CONNECTIONS; i++) {
    if (connConfigs[i].used && connConfigs[i].connHandle == handle) {
      connConfigs[i].used = false;
      connConfigs[i].connHandle = BLE_HS_CONN_HANDLE_NONE;
      connConfigs[i].delayMs = 0;
      connConfigs[i].muted = false;
      return;
    }
  }
}

// ---------- BLE callbacks ----------
class ServerCB : public NimBLEServerCallbacks {
  void onConnect(NimBLEServer* server, ble_gap_conn_desc* desc) override {
    if (!desc) return;
    portENTER_CRITICAL(&ringMux);
    connected = true;
    portEXIT_CRITICAL(&ringMux);
    // 15 ms connection interval, no latency, 4 s supervision timeout.
    server->updateConnParams(desc->conn_handle, 12, 12, 0, 400);
    Serial.printf("[ble] connected (handle %u, %u total)\n", desc->conn_handle, server->getConnectedCount());
    // Keep advertising so the second device can join.
    if (server->getConnectedCount() < CONFIG_BT_NIMBLE_MAX_CONNECTIONS) NimBLEDevice::startAdvertising();
  }
  void onDisconnect(NimBLEServer* server, ble_gap_conn_desc* desc) override {
    uint16_t handle = desc ? desc->conn_handle : BLE_HS_CONN_HANDLE_NONE;
    bool stillConnected = server->getConnectedCount() > 0;
    portENTER_CRITICAL(&ringMux);
    clearConnConfigLocked(handle);
    if (handle == activeConn) {
      activeConn = BLE_HS_CONN_HANDLE_NONE;
      activeDelayMs = 0;
      activeMuted = false;
      ringResetLocked();
    }
    connected = stillConnected;
    portEXIT_CRITICAL(&ringMux);
    Serial.printf("[ble] disconnected (handle %u), advertising\n", handle);
    NimBLEDevice::startAdvertising();
  }
};

class AudioCB : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic* c, ble_gap_conn_desc* desc) override {
    if (!desc) return;
    const std::string& v = c->getValue();
    if (v.size() != PKT_SIZE || (uint8_t)v[0] != PKT_MAGIC) return;

    const uint8_t* p = (const uint8_t*)v.data();
    uint16_t seq = (uint16_t)(p[1] | (p[2] << 8));
    uint32_t ts  = (uint32_t)p[3] | ((uint32_t)p[4] << 8) | ((uint32_t)p[5] << 16) | ((uint32_t)p[6] << 24);
    const uint8_t* s = p + PKT_HEADER;
    uint32_t now = millis();
    uint16_t handle = desc->conn_handle;
    bool switchedSource = false;

    portENTER_CRITICAL(&ringMux);
    if (handle != activeConn) {
      bool sourceIdle = (activeConn == BLE_HS_CONN_HANDLE_NONE) || ((uint32_t)(now - lastAudioMs) > SOURCE_TIMEOUT_MS);
      if (!sourceIdle) {
        portEXIT_CRITICAL(&ringMux);
        return;                           // another device is still playing; ignore
      }
      activeConn = handle;
      applyActiveConnConfigLocked(handle);
      ringResetLocked();
      switchedSource = true;
    } else if (((uint32_t)(now - lastAudioMs) > SOURCE_TIMEOUT_MS) || (seq == 0 && ts == 0)) {
      // Same device started a new stream or resumed after idle: reset sequence tracking cleanly.
      ringResetLocked();
    }
    lastAudioMs = now;

    if (haveSeq) {
      uint16_t expected = (uint16_t)(lastSeq + 1);
      uint16_t gap = (uint16_t)(seq - expected);
      if (gap < 500) statDroppedPkts += gap;   // more (10 s) is a restarted or older sequence, not loss
    }
    lastSeq = seq;
    haveSeq = true;
    for (int i = 0; i < SAMPLES_PER_PKT; i++) {
      int16_t sample = (int16_t)(s[2 * i] | (s[2 * i + 1] << 8));
      ringPushLocked(sample);
    }
    portEXIT_CRITICAL(&ringMux);

    if (switchedSource) {
      Serial.printf("[ble] audio source -> handle %u\n", handle);
    }
  }
};

class ConfigCB : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic* c, ble_gap_conn_desc* desc) override {
    if (!desc) return;
    const std::string& v = c->getValue();
    if (v.size() < 3) return;
    const uint8_t* p = (const uint8_t*)v.data();
    uint16_t d = (uint16_t)(p[0] | (p[1] << 8));
    if (d > 2000) d = 2000;
    bool m = p[2] != 0;
    uint16_t handle = desc->conn_handle;

    portENTER_CRITICAL(&ringMux);
    setConnConfigLocked(handle, d, m);
    portEXIT_CRITICAL(&ringMux);

    Serial.printf("[cfg] handle=%u extraDelay=%u ms mute=%d\n", handle, d, m ? 1 : 0);
  }
};

// ---------- I²S ----------
static void i2sSetup() {
  i2s_config_t cfg = {};
  cfg.mode = (i2s_mode_t)(I2S_MODE_MASTER | I2S_MODE_TX);
  cfg.sample_rate = OUT_RATE;
  cfg.bits_per_sample = I2S_BITS_PER_SAMPLE_16BIT;
  cfg.channel_format = I2S_CHANNEL_FMT_RIGHT_LEFT;
  cfg.communication_format = I2S_COMM_FORMAT_STAND_I2S;
  cfg.intr_alloc_flags = ESP_INTR_FLAG_LEVEL1;
  cfg.dma_buf_count = 8;
  cfg.dma_buf_len = 64;
  cfg.use_apll = true;                    // cleaner clock for the DAC
  cfg.tx_desc_auto_clear = true;
#ifdef BOARD_A1S
  cfg.mclk_multiple = I2S_MCLK_MULTIPLE_256;
#endif
  esp_err_t err = i2s_driver_install(I2S_NUM_0, &cfg, 0, nullptr);
  if (err != ESP_OK) Serial.printf("[i2s] driver_install failed: %d\n", (int)err);

  i2s_pin_config_t pins = {};
#ifdef BOARD_A1S
  pins.mck_io_num = PIN_MCLK;             // ES8388 needs MCLK (256 × fs)
#else
  pins.mck_io_num = I2S_PIN_NO_CHANGE;
#endif
  pins.bck_io_num = PIN_BCK;
  pins.ws_io_num = PIN_LRCK;
  pins.data_out_num = PIN_DIN;
  pins.data_in_num = I2S_PIN_NO_CHANGE;
  err = i2s_set_pin(I2S_NUM_0, &pins);
  if (err != ESP_OK) Serial.printf("[i2s] set_pin failed: %d\n", (int)err);
  err = i2s_zero_dma_buffer(I2S_NUM_0);
  if (err != ESP_OK) Serial.printf("[i2s] zero_dma_buffer failed: %d\n", (int)err);
}

// ---------- Output mute (DAC-specific) ----------
static volatile bool wantMute = true;     // set by audio task, applied by loop()/GPIO

#ifdef BOARD_A1S
// Minimal ES8388 bring-up: slave mode, I²S 16-bit, DAC → LOUT1/ROUT1 (headphone/line jack)
// and LOUT2/ROUT2 (speaker amp, which we leave powered off via PA_EN).
static bool esWrite(uint8_t reg, uint8_t val) {
  Wire.beginTransmission(ES8388_ADDR);
  Wire.write(reg);
  Wire.write(val);
  return Wire.endTransmission() == 0;
}

static void codecInit() {
  pinMode(PIN_PA_EN, OUTPUT);
  digitalWrite(PIN_PA_EN, LOW);
  Wire.begin(PIN_I2C_SDA, PIN_I2C_SCL, 100000);
  delay(10);
  bool ok = true;
  ok &= esWrite(0x19, 0x04);   // DACCONTROL3: DAC mute while configuring
  ok &= esWrite(0x01, 0x50);   // CONTROL2: power up analogue, VREF
  ok &= esWrite(0x02, 0x00);   // CHIPPOWER: everything on
  ok &= esWrite(0x08, 0x00);   // MASTERMODE: slave
  ok &= esWrite(0x04, 0xC0);   // DACPOWER: DAC off during setup
  ok &= esWrite(0x00, 0x12);   // CONTROL1: play mode
  ok &= esWrite(0x17, 0x18);   // DACCONTROL1: I²S, 16-bit
  ok &= esWrite(0x18, 0x02);   // DACCONTROL2: single speed, MCLK/LRCK = 256
  ok &= esWrite(0x26, 0x00);   // DACCONTROL16: mixer inputs (unused)
  ok &= esWrite(0x27, 0x90);   // DACCONTROL17: L DAC → L mixer, 0 dB
  ok &= esWrite(0x2A, 0x90);   // DACCONTROL20: R DAC → R mixer, 0 dB
  ok &= esWrite(0x2B, 0x80);   // DACCONTROL21: DAC/ADC share LRCK
  ok &= esWrite(0x2D, 0x00);   // DACCONTROL23: vroi = 0
  ok &= esWrite(0x1A, 0x00);   // DACCONTROL4: L DAC digital volume 0 dB
  ok &= esWrite(0x1B, 0x00);   // DACCONTROL5: R DAC digital volume 0 dB
  ok &= esWrite(0x2E, 0x1E);   // LOUT1 volume ≈ 0 dB
  ok &= esWrite(0x2F, 0x1E);   // ROUT1
  ok &= esWrite(0x30, 0x1E);   // LOUT2
  ok &= esWrite(0x31, 0x1E);   // ROUT2
  ok &= esWrite(0x04, 0x3C);   // DACPOWER: DAC on, LOUT1/ROUT1/LOUT2/ROUT2 on
  Serial.printf("[codec] ES8388 init %s\n", ok ? "ok" : "FAILED (check I2C / board variant)");
}

static void applyMute(bool m) {
  static int last = -1;
  if (last == (int)m) return;
  last = m;
  esWrite(0x19, m ? 0x04 : 0x00);   // DACCONTROL3 soft mute bit
}
#else
static void codecInit() {
  pinMode(PIN_XSMT, OUTPUT);
  digitalWrite(PIN_XSMT, LOW);
}
static void applyMute(bool m) { digitalWrite(PIN_XSMT, m ? LOW : HIGH); }
#endif

// ---------- Reconstruction LPF (2nd-order Butterworth biquad at OUT_RATE) ----------
struct BiquadF {
  float b0 = 1.0f, b1 = 0.0f, b2 = 0.0f, a1 = 0.0f, a2 = 0.0f;
  float z1 = 0.0f, z2 = 0.0f;

  void setLowPass(float sampleRate, float cutoff, float q) {
    static constexpr float kPi = 3.14159265358979323846f;
    float w0 = 2.0f * kPi * cutoff / sampleRate;
    float alpha = sinf(w0) / (2.0f * q);
    float cosw0 = cosf(w0);
    float a0 = 1.0f + alpha;
    b0 = ((1.0f - cosw0) * 0.5f) / a0;
    b1 = (1.0f - cosw0) / a0;
    b2 = ((1.0f - cosw0) * 0.5f) / a0;
    a1 = (-2.0f * cosw0) / a0;
    a2 = (1.0f - alpha) / a0;
    z1 = 0.0f;
    z2 = 0.0f;
  }

  inline float process(float x) {
    float y = b0 * x + z1;
    z1 = b1 * x - a1 * y + z2;
    z2 = b2 * x - a2 * y;
    return y;
  }
};

// ---------- Audio task ----------
// Pops one 1 kHz sample per iteration, emits UPSAMPLE stereo frames at OUT_RATE. i2s_write blocks
// on the DMA clock, so this loop is paced by the DAC and consumes exactly 1000 samples/s nominal.
static void audioTask(void*) {
  static constexpr float RAMP_STEP = 1.0f / (0.008f * (float)OUT_RATE);  // 8 ms clickless ramp
  BiquadF reconLpf;
  reconLpf.setLowPass((float)OUT_RATE, 180.0f, 0.70710678f);

  int16_t prev = 0;
  bool playing = false;
  uint32_t silentMs = 0;
  uint32_t iter = 0;
  float rampGain = 0.0f;
  bool prevWantMute = true;
  int16_t frames[UPSAMPLE * 2];
  size_t written;

  for (;;) {
    int16_t cur = 0;
    bool haveSample = false;
    bool isMuted = false;
    bool isConnected = false;
    bool startedNow = false;
    bool underranNow = false;

    portENTER_CRITICAL(&ringMux);
    if (needRebuffer) {
      playing = false;
      needRebuffer = false;
    }
    uint32_t fill = ringFillLocked();
    uint32_t target = BASE_JITTER_MS + activeDelayMs;
    isMuted = activeMuted;
    isConnected = connected;

    if (!playing) {
      if (fill >= target) {
        playing = true;
        startedNow = true;
      }
    }

    if (playing) {
      if (fill == 0) {
        playing = false;
        statUnderruns++;
        underranNow = true;
      } else {
        cur = ring[ringTail];
        haveSample = true;
        iter++;
        int32_t diff = (int32_t)fill - (int32_t)target;
        if (diff > FAST_RETARGET_THRESHOLD && (iter % 5) == 0 && fill >= 2) {
          // Fast slew down when active extraDelayMs decreases (200 ms/s).
          ringTail = (ringTail + 2) & (RING_SIZE - 1);
        } else if (diff < -FAST_RETARGET_THRESHOLD && (iter % 5) == 0) {
          // Fast slew up when active extraDelayMs increases: repeat sample without moving tail back.
        } else if ((iter % 1000) == 0) {
          // Crystal drift control: once a second, nudge towards target by one sample.
          if (diff > DRIFT_TOLERANCE && fill >= 2) {
            ringTail = (ringTail + 2) & (RING_SIZE - 1);
          } else if (diff < -DRIFT_TOLERANCE) {
            // Repeat one sample (we're running fast).
          } else {
            ringTail = (ringTail + 1) & (RING_SIZE - 1);
          }
        } else {
          ringTail = (ringTail + 1) & (RING_SIZE - 1);
        }
      }
    }
    portEXIT_CRITICAL(&ringMux);

    if (startedNow) evAudioStarts = evAudioStarts + 1;
    if (underranNow) evAudioUnderruns = evAudioUnderruns + 1;

    bool outputSilent = !haveSample || isMuted || !isConnected;
    if (outputSilent) {
      if (silentMs <= 500) silentMs++;
      // Hold prev while ramping out so underrun/mute does not produce a step click.
      cur = (rampGain > 0.0f) ? prev : 0;
    } else {
      silentMs = 0;
    }

    // Soft-mute the DAC after half a second of silence (once ramped out); un-mute immediately on audio.
    bool nextMute = (silentMs > 500 || (isMuted && rampGain <= 0.0f));
    wantMute = nextMute;
    if (nextMute != prevWantMute) {
      prevWantMute = nextMute;
#ifndef BOARD_A1S
      applyMute(nextMute);            // GPIO is cheap enough to do here
#else
      if (loopTaskHandle) xTaskNotifyGive(loopTaskHandle);
#endif
    }

    // Linear interpolation prev → cur across UPSAMPLE output frames, followed by 180 Hz
    // reconstruction LPF and 8 ms clickless gain ramp, duplicated to L and R.
    float fPrev = (float)prev;
    float fDiff = (float)(cur - prev);
    for (int k = 0; k < UPSAMPLE; k++) {
      if (outputSilent) {
        if (rampGain > 0.0f) {
          rampGain -= RAMP_STEP;
          if (rampGain < 0.0f) rampGain = 0.0f;
        }
      } else {
        if (rampGain < 1.0f) {
          rampGain += RAMP_STEP;
          if (rampGain > 1.0f) rampGain = 1.0f;
        }
      }
      float interp = fPrev + fDiff * ((float)(k + 1) / (float)UPSAMPLE);
      float filtered = reconLpf.process(interp) * rampGain;
      if (filtered > 32767.0f) filtered = 32767.0f;
      else if (filtered < -32767.0f) filtered = -32767.0f;
      int16_t out = (int16_t)filtered;
      frames[2 * k] = out;
      frames[2 * k + 1] = out;
    }
    prev = (outputSilent && rampGain <= 0.0f) ? 0 : cur;
    i2s_write(I2S_NUM_0, frames, sizeof(frames), &written, portMAX_DELAY);
  }
}

// ---------- Setup / loop ----------
void setup() {
  Serial.begin(115200);
  codecInit();
  i2sSetup();

  NimBLEDevice::init("BassSub");
  NimBLEDevice::setPower(ESP_PWR_LVL_P9);
  NimBLEDevice::setMTU(247);

  NimBLEServer* server = NimBLEDevice::createServer();
  server->advertiseOnDisconnect(false);      // we restart advertising ourselves
  server->setCallbacks(new ServerCB());

  NimBLEService* svc = server->createService(SVC_UUID);
  NimBLECharacteristic* audio = svc->createCharacteristic(AUDIO_UUID, NIMBLE_PROPERTY::WRITE_NR);
  audio->setCallbacks(new AudioCB());
  NimBLECharacteristic* config = svc->createCharacteristic(CONFIG_UUID, NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::READ);
  uint8_t zeroCfg[3] = {0, 0, 0};
  config->setValue(zeroCfg, sizeof(zeroCfg));
  config->setCallbacks(new ConfigCB());
  statusChar = svc->createCharacteristic(STATUS_UUID, NIMBLE_PROPERTY::NOTIFY | NIMBLE_PROPERTY::READ);
  uint8_t zeroStatus[6] = {0, 0, 0, 0, 0, 0};
  statusChar->setValue(zeroStatus, sizeof(zeroStatus));
  svc->start();

  NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
  adv->addServiceUUID(SVC_UUID);
  adv->setScanResponse(true);
  adv->setMinInterval(32);   // 20 ms
  adv->setMaxInterval(64);   // 40 ms
  adv->start();

  loopTaskHandle = xTaskGetCurrentTaskHandle();
  xTaskCreatePinnedToCore(audioTask, "audio", 4096, nullptr, configMAX_PRIORITIES - 2, nullptr, 1);
  Serial.println("[boot] BassSub advertising");
}

void loop() {
  static uint32_t lastStatus = 0;
  static uint32_t printedStarts = 0;
  static uint32_t printedUnderruns = 0;
  uint32_t now = millis();

#ifdef BOARD_A1S
  applyMute(wantMute);              // I²C write; done here, woken promptly by audioTask
#endif

  uint32_t s = evAudioStarts;
  if (s != printedStarts) {
    printedStarts = s;
    Serial.println("[audio] start");
  }
  uint32_t u = evAudioUnderruns;
  if (u != printedUnderruns) {
    printedUnderruns = u;
    Serial.println("[audio] underrun, rebuffering");
  }

  if (statusChar && (uint32_t)(now - lastStatus) >= 500) {
    portENTER_CRITICAL(&ringMux);
    bool isConn = connected;
    uint16_t fill = (uint16_t)ringFillLocked();
    uint16_t dropped = statDroppedPkts;
    uint16_t underruns = statUnderruns;
    portEXIT_CRITICAL(&ringMux);

    if (isConn) {
      lastStatus = now;
      uint8_t buf[6] = {
        (uint8_t)(fill & 0xFF), (uint8_t)(fill >> 8),
        (uint8_t)(dropped & 0xFF), (uint8_t)(dropped >> 8),
        (uint8_t)(underruns & 0xFF), (uint8_t)(underruns >> 8),
      };
      statusChar->setValue(buf, sizeof(buf));
      statusChar->notify();
    }
  }
  ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(50));
}
