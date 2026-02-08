/*
 * Meow Sense Tag Firmware for nRF5340 (MDBT53 Module)
 *
 * Based on OpenEarable v2 hardware reference design.
 *
 * Features:
 * - KTD2026 RGB LED driver control via I2C
 * - BQ25120A PMIC with LDO/LS power rail management
 * - BQ27220 Fuel Gauge
 * - BLE NUS command interface for LED control
 * - Connection status indication
 *
 * Commands:
 * - LED:R,G,B  - Set RGB color (0-255)
 * - MODE:OFF   - Turn off LED
 * - MODE:BREATHE - Breathing effect
 * - STATUS     - Query current state
 * - BAT        - Read battery status
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/services/nus.h>
#include <zephyr/bluetooth/uuid.h>
#include <zephyr/device.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/i2c.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/usb/usb_device.h>

LOG_MODULE_REGISTER(meow_sense, LOG_LEVEL_INF);

/* ========================================
 * Early HW Init: P0.17 (BQ25120A CD pin)
 *
 * Pin mapping (from MDBT53 datasheet + OpenEarable DTS):
 *   MDBT53 pin 26 (CC_#CD) = P0.17 → BQ25120A CD pin (E2)
 *   MDBT53 pin 22 (ON+BTN) = P1.05 → button signal (via Q2 MOSFET)
 *
 * BQ25120A CD pin behaviour (from datasheet):
 *   Battery only (no USB):
 *     CD=HIGH  → Exit High-Z / Ship mode, I2C accessible
 *     CD=LOW   → Enter High-Z / Ship mode (low power, I2C off)
 *   USB connected (PG active):
 *     CD=HIGH  → Disable charging
 *     CD=LOW   → Enable charging
 *
 * We drive CD (P0.17) HIGH at boot so BQ25120A is accessible for I2C.
 *
 * APPROTECT: We do NOT write to UICR or CTRLAP here.
 * OpenEarable does not touch APPROTECT in firmware at all.
 * Zephyr's default SOC init handles CTRLAP based on UICR value.
 * The flash script is responsible for setting UICR.APPROTECT.
 * ======================================== */
static int early_hw_init(void) {
  /* Drive P0.17 (BQ25120A CD) HIGH immediately.
   * This wakes the BQ25120A from Hi-Z mode so I2C is accessible.
   * Using raw register writes because GPIO driver isn't ready yet. */
  NRF_P0_S->PIN_CNF[17] = (GPIO_PIN_CNF_DIR_Output << GPIO_PIN_CNF_DIR_Pos) |
                           (GPIO_PIN_CNF_INPUT_Disconnect << GPIO_PIN_CNF_INPUT_Pos) |
                           (GPIO_PIN_CNF_DRIVE_S0H1 << GPIO_PIN_CNF_DRIVE_Pos);
  NRF_P0_S->OUTSET = (1UL << 17);

  return 0;
}
SYS_INIT(early_hw_init, PRE_KERNEL_1, 0);

/* ========================================
 * I2C Addresses
 * ======================================== */
#define KTD2026_ADDR 0x30
#define BQ25120A_ADDR 0x6A
#define BQ27220_ADDR 0x55

/* ========================================
 * BQ25120A Registers (from OpenEarable / datasheet)
 * NOTE: There is NO register 0x06! The old code had this wrong.
 * ======================================== */
#define BQ25120_REG_STATUS     0x00  /* Status & Ship Mode Reset */
#define BQ25120_REG_FAULTS     0x01  /* Faults & Fault Mask */
#define BQ25120_REG_TS_CTRL    0x02  /* TS Control & Faults */
#define BQ25120_REG_FAST_CHG   0x03  /* Fast Charge Control */
#define BQ25120_REG_TERM_CTRL  0x04  /* Termination / Pre-charge */
#define BQ25120_REG_BAT_V_CTRL 0x05  /* Battery Voltage Control */
/* 0x06 does NOT exist - was a bug in old code! */
#define BQ25120_REG_LS_LDO     0x07  /* Load Switch / LDO Control */
#define BQ25120_REG_BTN_CTRL   0x08  /* Push Button Control */
#define BQ25120_REG_ILIM_UVLO  0x09  /* ILIM & UVLO Control */

/* ========================================
 * BQ27220 Commands (Standard)
 * ======================================== */
#define BQ27220_CMD_VOLTAGE 0x08  /* mV */
#define BQ27220_CMD_CURRENT 0x0C  /* mA */
#define BQ27220_CMD_SOC 0x2C      /* % */
#define BQ27220_CMD_TEMP 0x06     /* 0.1 K */
#define BQ27220_CMD_FULL_CAP 0x12 /* mAh */

/* ========================================
 * KTD2026 Registers
 * ======================================== */
#define REG_EN_RST 0x00       /* Enable Control / Reset */
#define REG_FLASH_PERIOD 0x01 /* Flash Period */
#define REG_PWM1_TIMER 0x02   /* PWM1 Timer */
#define REG_PWM2_TIMER 0x03   /* PWM2 Timer */
#define REG_LED_EN 0x04       /* LED Enable */
#define REG_RAMP_RATE 0x05    /* Ramp Rate */
#define REG_LED1_CURRENT 0x06 /* LED1 (Red) Current */
#define REG_LED2_CURRENT 0x07 /* LED2 (Green) Current */
#define REG_LED3_CURRENT 0x08 /* LED3 (Blue) Current */

/* LED Enable bits */
#define LED1_EN_ALWAYS_ON 0x01
#define LED2_EN_ALWAYS_ON 0x04
#define LED3_EN_ALWAYS_ON 0x10
#define LED1_EN_PWM1 0x02
#define LED2_EN_PWM1 0x08
#define LED3_EN_PWM1 0x20

/* ========================================
 * Device Handles
 * ======================================== */

static const struct device *i2c_dev;

/* ========================================
 * LED State
 * ======================================== */

typedef enum { LED_MODE_OFF, LED_MODE_SOLID, LED_MODE_BREATHE } led_mode_t;

static struct {
  uint8_t r;
  uint8_t g;
  uint8_t b;
  led_mode_t mode;
} led_state = {.r = 0, .g = 0, .b = 255, .mode = LED_MODE_SOLID};

/* ========================================
 * BLE State
 * ======================================== */

static bool ble_connected = false;
static struct bt_conn *current_conn = NULL;

/* ========================================
 * I2C Helper
 * ======================================== */

static int i2c_write_reg(uint8_t addr, uint8_t reg, uint8_t value) {
  uint8_t buf[2] = {reg, value};
  return i2c_write(i2c_dev, buf, 2, addr);
}

static int i2c_read_reg(uint8_t addr, uint8_t reg, uint8_t *value) {
  return i2c_write_read(i2c_dev, addr, &reg, 1, value, 1);
}

static int i2c_read_bytes(uint8_t addr, uint8_t reg, uint8_t *buf,
                          uint8_t len) {
  return i2c_write_read(i2c_dev, addr, &reg, 1, buf, len);
}

/* ========================================
 * BQ25120A (PMIC) Driver
 *
 * Key insight from OpenEarable:
 * - CD pin must be HIGH to wake BQ25120A from High-Z / Ship mode
 * - CD pin must be HIGH during I2C communication (BQ25120A wakes on CD rising edge)
 * - After I2C, CD can go LOW to enter High-Z (low power) when on battery
 * - Register 0x07 (LS_LDO) controls the 3.3V output to sensors/LED
 * - There is NO register 0x06 — our old code was writing to a ghost register!
 * ======================================== */

static void bq25120_cd_high(void) {
  /* Wake BQ25120A — required before any I2C communication (on battery)
   * CD pin = P0.17 (MDBT53 pin 26 = CC_#CD) */
  const struct device *gpio0 = DEVICE_DT_GET(DT_NODELABEL(gpio0));
  if (device_is_ready(gpio0)) {
    gpio_pin_set(gpio0, 17, 1);
  }
}

static void __attribute__((unused)) bq25120_cd_low(void) {
  /* Allow BQ25120A to enter High-Z (low power) when on battery only
   * CD pin = P0.17 (MDBT53 pin 26 = CC_#CD) */
  const struct device *gpio0 = DEVICE_DT_GET(DT_NODELABEL(gpio0));
  if (device_is_ready(gpio0)) {
    gpio_pin_set(gpio0, 17, 0);
  }
}

static int bq25120_init(void) {
  int ret;
  uint8_t val;

  /* Ensure CD is HIGH so BQ25120A is awake for I2C */
  bq25120_cd_high();
  k_msleep(2); /* Wait for BQ25120A to wake from High-Z (datasheet: ~1ms) */

  /* 1. Read Status to check I2C connection */
  ret = i2c_read_reg(BQ25120A_ADDR, BQ25120_REG_STATUS, &val);
  if (ret < 0) {
    LOG_ERR("BQ25120A not found on I2C: %d", ret);
    return ret;
  }
  LOG_INF("BQ25120A Status: 0x%02X", val);

  /* 2. Read and clear faults */
  ret = i2c_read_reg(BQ25120A_ADDR, BQ25120_REG_FAULTS, &val);
  LOG_INF("BQ25120A Faults: 0x%02X", val);

  /* 3. Disable TS (temperature sense) — OpenEarable does this.
   * TS pin may be floating on our board, causing false TS faults.
   * Bit 7 of TS_CTRL register: 0 = TS disabled */
  ret = i2c_read_reg(BQ25120A_ADDR, BQ25120_REG_TS_CTRL, &val);
  if (ret == 0) {
    val &= ~(1 << 7); /* Clear bit 7 to disable TS */
    ret = i2c_write_reg(BQ25120A_ADDR, BQ25120_REG_TS_CTRL, val);
    if (ret == 0) LOG_INF("BQ25120A TS disabled");
  }

  /* 4. Set charging current: ~50mA safe default.
   * Register 0x03 bits[7:2] = ICHG code. ICHG = 5mA + code × 1mA (approx).
   * For 50mA: code ≈ 45 → 0x2D << 2. But datasheet range varies.
   * Use 0x14 (~25mA) for safety to start. Bit1=HZ_MODE(0), Bit0=CE(0=enable). */
  ret = i2c_write_reg(BQ25120A_ADDR, BQ25120_REG_FAST_CHG, 0x14);
  if (ret < 0) LOG_ERR("Failed to set ICHG");

  /* 5. Enable LDO at 3.3V — THIS IS CRITICAL!
   * Register 0x07 (LS_LDO_CTRL):
   *   Bit 7: LS_LDO_EN (1 = enabled)
   *   Bits 6-2: LDO voltage code
   *   Bit 1: reserved
   *   Bit 0: LS/LDO mode (0=LDO, 1=Load Switch)
   *
   * For 3.3V LDO: EN=1, voltage code for 3.3V.
   * OpenEarable uses write_LDO_voltage_control(3.3) which sets this register.
   * BQ25120A LDO range: 0.8V to 3.3V, 100mV steps.
   * 3.3V code: (3.3 - 0.8) / 0.1 = 25 = 0x19
   * Register value: (1<<7) | (0x19<<2) | 0 = 0x80 | 0x64 = 0xE4
   */
  ret = i2c_write_reg(BQ25120A_ADDR, BQ25120_REG_LS_LDO, 0xE4);
  if (ret < 0) {
    LOG_ERR("Failed to enable LDO 3.3V");
  } else {
    LOG_INF("BQ25120A LDO 3.3V enabled (reg 0x07 = 0xE4)");
  }

  /* Wait for LDO output to stabilize */
  k_msleep(1);

  LOG_INF("BQ25120A init complete");
  return 0;
}

/* ========================================
 * BQ27220 (Fuel Gauge) Driver
 * ======================================== */

static int bq27220_get_data(uint16_t *voltage, int16_t *current,
                            uint16_t *soc) {
  int ret;
  uint8_t buf[2];

  /* Voltage (0x08) */
  ret = i2c_read_bytes(BQ27220_ADDR, BQ27220_CMD_VOLTAGE, buf, 2);
  if (ret < 0)
    return ret;
  *voltage = (buf[1] << 8) | buf[0];

  /* State of Charge (0x2C) */
  ret = i2c_read_bytes(BQ27220_ADDR, BQ27220_CMD_SOC, buf, 2);
  if (ret < 0)
    return ret;
  *soc = (buf[1] << 8) | buf[0];

  /* Current (0x0C) */
  ret = i2c_read_bytes(BQ27220_ADDR, BQ27220_CMD_CURRENT, buf, 2);
  if (ret < 0)
    return ret;
  *current = (int16_t)((buf[1] << 8) | buf[0]);

  return 0;
}

/* ========================================
 * KTD2026 Driver Functions
 * ======================================== */

/* ... (KTD2026 functions retained but omitted for brevity in editing
 * replacement) ... */
/* We need to re-include KTD logic since replace_file works on chunks or full
   file. I will write the FULL KTD section here to be safe and correct. */

static int ktd2026_write_reg(uint8_t reg, uint8_t value) {
  return i2c_write_reg(KTD2026_ADDR, reg, value);
}

static int ktd2026_init(void) {
  int ret;
  ret = ktd2026_write_reg(REG_EN_RST, 0x07); /* Reset */
  if (ret < 0)
    return ret;
  k_msleep(10);
  ret = ktd2026_write_reg(REG_EN_RST, 0x00); /* Normal */
  if (ret < 0)
    return ret;
  return 0;
}

static int ktd2026_set_color(uint8_t r, uint8_t g, uint8_t b) {
  ktd2026_write_reg(REG_LED1_CURRENT, r);
  ktd2026_write_reg(REG_LED2_CURRENT, g);
  ktd2026_write_reg(REG_LED3_CURRENT, b);
  uint8_t led_en = 0;
  if (r > 0)
    led_en |= LED1_EN_ALWAYS_ON;
  if (g > 0)
    led_en |= LED2_EN_ALWAYS_ON;
  if (b > 0)
    led_en |= LED3_EN_ALWAYS_ON;
  return ktd2026_write_reg(REG_LED_EN, led_en);
}

static int ktd2026_set_breathe(uint8_t r, uint8_t g, uint8_t b) {
  ktd2026_write_reg(REG_LED1_CURRENT, r);
  ktd2026_write_reg(REG_LED2_CURRENT, g);
  ktd2026_write_reg(REG_LED3_CURRENT, b);
  ktd2026_write_reg(REG_FLASH_PERIOD, 0x02);
  ktd2026_write_reg(REG_PWM1_TIMER, 0x50);
  ktd2026_write_reg(REG_RAMP_RATE, 0x28);
  uint8_t led_en = 0;
  if (r > 0)
    led_en |= LED1_EN_PWM1;
  if (g > 0)
    led_en |= LED2_EN_PWM1;
  if (b > 0)
    led_en |= LED3_EN_PWM1;
  return ktd2026_write_reg(REG_LED_EN, led_en);
}

static int ktd2026_off(void) { return ktd2026_write_reg(REG_LED_EN, 0x00); }

static void led_update(void) {
  switch (led_state.mode) {
  case LED_MODE_OFF:
    ktd2026_off();
    break;
  case LED_MODE_SOLID:
    ktd2026_set_color(led_state.r, led_state.g, led_state.b);
    break;
  case LED_MODE_BREATHE:
    ktd2026_set_breathe(led_state.r, led_state.g, led_state.b);
    break;
  }
}

static void led_show_advertising(void) {
  led_state.r = 0;
  led_state.g = 0;
  led_state.b = 128;
  led_state.mode = LED_MODE_BREATHE;
  led_update();
}

static void led_show_connected(void) {
  led_state.r = 0;
  led_state.g = 128;
  led_state.b = 0;
  led_state.mode = LED_MODE_SOLID;
  led_update();
}

/* ========================================
 * BLE Command Parser with BAT Command
 * ======================================== */

static void send_nus_response(const char *msg) {
  if (current_conn) {
    bt_nus_send(current_conn, (const uint8_t *)msg, strlen(msg));
  }
}

static void handle_bat_command(void) {
  uint16_t voltage = 0, soc = 0;
  int16_t current = 0;
  char response[64];
  int ret;

  /* Get Fuel Gauge Data */
  ret = bq27220_get_data(&voltage, &current, &soc);
  if (ret < 0) {
    LOG_ERR("Failed to read Battery: %d", ret);
    send_nus_response("ERR:Battery Read Failed\n");
    return;
  }

  /* Print to Log */
  LOG_INF("BAT: %d mV, %d mA, %d%%", voltage, current, soc);

  /* Send BLE Response */
  snprintf(response, sizeof(response), "BAT:SOC=%d%%,V=%dmV,I=%dmA\n", soc,
           voltage, current);
  send_nus_response(response);
}

static void parse_led_command(const char *cmd) {
  char response[64];

  /* LED Command */
  if (strncmp(cmd, "LED:", 4) == 0) {
    int r, g, b;
    if (sscanf(cmd + 4, "%d,%d,%d", &r, &g, &b) == 3) {
      if (r >= 0 && r <= 255 && g >= 0 && g <= 255 && b >= 0 && b <= 255) {
        led_state.r = r;
        led_state.g = g;
        led_state.b = b;
        led_state.mode = LED_MODE_SOLID;
        led_update();
        snprintf(response, sizeof(response), "OK:LED=%d,%d,%d\n", r, g, b);
        send_nus_response(response);
        return;
      }
    }
  }

  /* BAT Command */
  if (strncmp(cmd, "BAT", 3) == 0) {
    handle_bat_command();
    return;
  }

  /* MODE Command */
  if (strncmp(cmd, "MODE:", 5) == 0) {
    const char *mode = cmd + 5;
    if (strcmp(mode, "OFF") == 0) {
      led_state.mode = LED_MODE_OFF;
      send_nus_response("OK:MODE=OFF\n");
    } else if (strcmp(mode, "BREATHE") == 0) {
      led_state.mode = LED_MODE_BREATHE;
      send_nus_response("OK:MODE=BREATHE\n");
    } else if (strcmp(mode, "SOLID") == 0) {
      led_state.mode = LED_MODE_SOLID;
      send_nus_response("OK:MODE=SOLID\n");
    }
    led_update();
    return;
  }

  /* STATUS Command */
  if (strncmp(cmd, "STATUS", 6) == 0) {
    snprintf(response, sizeof(response), "STATUS:LED=%d,%d,%d\n", led_state.r,
             led_state.g, led_state.b);
    send_nus_response(response);
    return;
  }
}

/* ========================================
 * BLE & Main Callbacks
 * ======================================== */

static void nus_received_cb(struct bt_conn *conn, const void *data,
                            uint16_t len, void *ctx) {
  char cmd[64];
  if (len >= sizeof(cmd))
    len = sizeof(cmd) - 1;
  memcpy(cmd, data, len);
  cmd[len] = '\0';
  while (len > 0 && (cmd[len - 1] == '\n' || cmd[len - 1] == '\r'))
    cmd[--len] = '\0';
  LOG_INF("NUS received: %s", cmd);
  parse_led_command(cmd);
}

static struct bt_nus_cb nus_cb = {.received = nus_received_cb};

static void connected(struct bt_conn *conn, uint8_t err) {
  if (err)
    return;
  ble_connected = true;
  current_conn = bt_conn_ref(conn);
  led_show_connected();
}

static void disconnected(struct bt_conn *conn, uint8_t reason) {
  ble_connected = false;
  if (current_conn) {
    bt_conn_unref(current_conn);
    current_conn = NULL;
  }
  led_show_advertising();
}

BT_CONN_CB_DEFINE(conn_callbacks) = {.connected = connected,
                                     .disconnected = disconnected};

static const struct bt_data ad[] = {
    BT_DATA_BYTES(BT_DATA_FLAGS, (BT_LE_AD_GENERAL | BT_LE_AD_NO_BREDR)),
    BT_DATA(BT_DATA_NAME_COMPLETE, CONFIG_BT_DEVICE_NAME,
            sizeof(CONFIG_BT_DEVICE_NAME) - 1),
};

/* Scan response: include NUS UUID so BLE scanners can filter by service */
static const struct bt_data sd[] = {
    BT_DATA_BYTES(BT_DATA_UUID128_ALL, BT_UUID_NUS_SRV_VAL),
};

static void start_advertising(void) {
  struct bt_le_adv_param adv_param = {
      .id = BT_ID_DEFAULT,
      .options = BT_LE_ADV_OPT_CONN,
      .interval_min = BT_GAP_ADV_FAST_INT_MIN_2,
      .interval_max = BT_GAP_ADV_FAST_INT_MAX_2,
  };
  bt_le_adv_start(&adv_param, ad, ARRAY_SIZE(ad), sd, ARRAY_SIZE(sd));
  led_show_advertising();
}

int main(void) {
  int err;

  LOG_INF("=== Meow Sense Tag Firmware ===");
  LOG_INF("Boot: P0.17 (CD) = %d", (NRF_P0_S->OUT >> 17) & 1);

  /* USB CDC init (non-blocking) */
  err = usb_enable(NULL);
  LOG_INF("usb_enable: %d", err);
  k_msleep(500);

  /* ---- Power Rail Sequencing (based on OpenEarable) ----
   *
   * OpenEarable board_init.c sets up two load switches:
   *   P1.11 → 1.8V load switch (sensors/peripherals)
   *   P0.14 → 3.3V rail control (BQ25120A LDO/LS output enable)
   *
   * BQ25120A's LDO output (register 0x07) provides 3.3V.
   * The KTD2026 and other 3.3V devices need this rail active.
   *
   * Our sequence:
   *   1. Enable P1.11 (1.8V load switch)
   *   2. Init BQ25120A over I2C → enable LDO 3.3V (register 0x07)
   *   3. Wait for rails to stabilize
   *   4. Then init I2C peripherals (KTD2026, BQ27220)
   */

  /* Step 1: Enable P1.11 load switch (1.8V rail) */
  const struct device *gpio1_dev = DEVICE_DT_GET(DT_NODELABEL(gpio1));
  if (device_is_ready(gpio1_dev)) {
    gpio_pin_configure(gpio1_dev, 11, GPIO_OUTPUT_HIGH);
    gpio_pin_set(gpio1_dev, 11, 1);
    LOG_INF("P1.11 (1.8V load switch) enabled");
  } else {
    LOG_ERR("GPIO1 device not ready!");
  }

  /* Configure P0.17 (BQ25120A CD) as output-high via GPIO driver
   * (was set by raw register in SYS_INIT, now reinforce via driver) */
  const struct device *gpio0_dev = DEVICE_DT_GET(DT_NODELABEL(gpio0));
  if (device_is_ready(gpio0_dev)) {
    gpio_pin_configure(gpio0_dev, 17, GPIO_OUTPUT_HIGH);
    gpio_pin_set(gpio0_dev, 17, 1);
    LOG_INF("P0.17 (CD) confirmed HIGH via GPIO driver");
  }

  /* Step 1b: Enable P0.14 (LSCTRL) — 3.3V load switch
   * OpenEarable board_init.c drives P0.14 HIGH at POST_KERNEL.
   * BQ25120A LDO outputs 3.3V, but a load switch on P0.14 gates it
   * to the 3.3V peripherals (KTD2026, BQ27220, etc).
   * Without this, KTD2026 has no power → LED stays off! */
  if (device_is_ready(gpio0_dev)) {
    gpio_pin_configure(gpio0_dev, 14, GPIO_OUTPUT_HIGH);
    gpio_pin_set(gpio0_dev, 14, 1);
    LOG_INF("P0.14 (LSCTRL / 3.3V load switch) enabled");
  }

  k_msleep(10); /* Wait for 1.8V rail */

  /* Step 2: Init I2C bus */
  i2c_dev = DEVICE_DT_GET(DT_NODELABEL(i2c1));
  if (!device_is_ready(i2c_dev)) {
    LOG_ERR("I2C1 not ready - check pins / power");
  } else {
    LOG_INF("I2C1 ready");
  }

  /* Step 3: Init BQ25120A PMIC → this enables 3.3V LDO via register 0x07 */
  if (device_is_ready(i2c_dev)) {
    err = bq25120_init();
    if (err) {
      LOG_WRN("BQ25120A init failed: %d (LDO 3.3V may not be active!)", err);
    }
  }

  /* Step 4: Wait for 3.3V LDO to stabilize before touching KTD2026 */
  k_msleep(5);

  /* Step 5: Read fuel gauge (BQ27220) */
  if (device_is_ready(i2c_dev)) {
    uint16_t v = 0, s = 0;
    int16_t c = 0;
    err = bq27220_get_data(&v, &c, &s);
    if (err)
      LOG_WRN("BQ27220 read failed: %d", err);
    else
      LOG_INF("Battery: %dmV, %d%%, %dmA", v, s, c);
  }

  /* Step 6: Init KTD2026 LED — AFTER 3.3V rail is up */
  if (device_is_ready(i2c_dev)) {
    err = ktd2026_init();
    LOG_INF("KTD2026 init: %d", err);
    err = ktd2026_set_color(0, 0, 128);
    LOG_INF("KTD2026 set blue: %d", err);
  }

  /* Step 7: BLE enable — blocks if network core not programmed! */
  LOG_INF("Starting BLE... (blocks if network core missing)");
  err = bt_enable(NULL);
  if (err) {
    LOG_ERR("BLE init failed: %d", err);
  } else {
    LOG_INF("BLE enabled OK");
    bt_nus_cb_register(&nus_cb, NULL);
    start_advertising();
    LOG_INF("Advertising started as '%s'", CONFIG_BT_DEVICE_NAME);
  }

  LOG_INF("Main loop running");
  int loop_cnt = 0;
  while (1) {
    k_sleep(K_SECONDS(5));
    LOG_INF("heartbeat %d", loop_cnt++);
  }
  return 0;
}