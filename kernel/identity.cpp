// SPDX-License-Identifier: GPL-3.0-or-later

#include "identity.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>
#include <string>

#include "path.h"

namespace idroid::identity {
namespace {

Identity g_id;
bool g_loaded = false;
unsigned g_scale = 3;

void set(char* dst, size_t cap, const char* v) { snprintf(dst, cap, "%s", v); }

bool parse_mac(const char* s, uint8_t out[6]) {
  unsigned b[6];
  if (sscanf(s, "%2x:%2x:%2x:%2x:%2x:%2x", &b[0], &b[1], &b[2], &b[3], &b[4], &b[5]) != 6) return false;
  for (int i = 0; i < 6; ++i) out[i] = static_cast<uint8_t>(b[i]);
  return true;
}

void format_mac(const uint8_t m[6], char* out, size_t cap) {
  snprintf(out, cap, "%02x:%02x:%02x:%02x:%02x:%02x", m[0], m[1], m[2], m[3], m[4], m[5]);
}

void random_bytes(uint8_t* dst, size_t len) {
  int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
  if (fd >= 0) {
    size_t got = 0;
    while (got < len) {
      ssize_t r = read(fd, dst + got, len - got);
      if (r <= 0) break;
      got += static_cast<size_t>(r);
    }
    close(fd);
    if (got == len) return;
  }
  timespec ts{};
  clock_gettime(CLOCK_MONOTONIC, &ts);
  uint64_t x = static_cast<uint64_t>(ts.tv_nsec) ^ (static_cast<uint64_t>(getpid()) << 16) ^ 0x9e3779b97f4a7c15ull;
  for (size_t i = 0; i < len; ++i) {
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    dst[i] = static_cast<uint8_t>(x & 0xff);
  }
}

void random_serial_chars(char* out, size_t len) {
  // Unambiguous uppercase alphanumeric characters (omits I, O, B? keeps Apple randomized pool).
  static constexpr char kAlpha[] = "0123456789ACDEFGHJKLMNPQRSTUVWXYZ";
  uint8_t r[32]{};
  if (len > sizeof r) len = sizeof r;
  random_bytes(r, len);
  for (size_t i = 0; i < len; ++i) out[i] = kAlpha[r[i] % (sizeof(kAlpha) - 1)];
  out[len] = 0;
}

void random_uuid(char* out, size_t cap) {
  uint8_t b[16];
  random_bytes(b, sizeof b);
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  snprintf(out, cap, "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
           b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]);
}

void apply(const char* k, const char* v) {
  if (!*v) return;
  if (!strcmp(k, "machine")) set(g_id.machine, sizeof g_id.machine, v);
  else if (!strcmp(k, "board")) set(g_id.board, sizeof g_id.board, v);
  else if (!strcmp(k, "target_type")) set(g_id.target_type, sizeof g_id.target_type, v);
  else if (!strcmp(k, "hostname")) set(g_id.hostname, sizeof g_id.hostname, v);
  else if (!strcmp(k, "os_build")) set(g_id.os_build, sizeof g_id.os_build, v);
  else if (!strcmp(k, "os_version")) set(g_id.os_version, sizeof g_id.os_version, v);
  else if (!strcmp(k, "kern_version")) set(g_id.kern_version, sizeof g_id.kern_version, v);
  else if (!strcmp(k, "panel_width")) g_id.panel_width = static_cast<uint32_t>(atoi(v));
  else if (!strcmp(k, "panel_height")) g_id.panel_height = static_cast<uint32_t>(atoi(v));
  else if (!strcmp(k, "panel_ppi")) g_id.panel_ppi = static_cast<uint32_t>(atoi(v));
  else if (!strcmp(k, "marketing_name")) set(g_id.marketing_name, sizeof g_id.marketing_name, v);
  else if (!strcmp(k, "serial_number")) set(g_id.serial_number, sizeof g_id.serial_number, v);
  else if (!strcmp(k, "mlb_serial")) set(g_id.mlb_serial, sizeof g_id.mlb_serial, v);
  else if (!strcmp(k, "model_number")) set(g_id.model_number, sizeof g_id.model_number, v);
  else if (!strcmp(k, "region_info")) set(g_id.region_info, sizeof g_id.region_info, v);
  else if (!strcmp(k, "regulatory_model")) set(g_id.regulatory_model, sizeof g_id.regulatory_model, v);
  else if (!strcmp(k, "platform_uuid")) set(g_id.platform_uuid, sizeof g_id.platform_uuid, v);
  else if (!strcmp(k, "kern_uuid")) set(g_id.kern_uuid, sizeof g_id.kern_uuid, v);
  else if (!strcmp(k, "disk_gb")) {
    unsigned long long gb = strtoull(v, nullptr, 10);
    g_id.disk_bytes = gb * 1000ULL * 1000ULL * 1000ULL;
  } else if (!strcmp(k, "wifi_mac")) parse_mac(v, g_id.wifi_mac);
  else if (!strcmp(k, "bt_mac")) parse_mac(v, g_id.bt_mac);
  else if (!strcmp(k, "eth_mac")) parse_mac(v, g_id.eth_mac);
}

void load_or_create_device_identity() {
  const char* root = path::root();
  if (!root || !*root) return;
  std::string dir(root);
  while (dir.size() > 1 && dir.back() == '/') dir.pop_back();
  size_t slash = dir.find_last_of('/');
  if (slash != std::string::npos) dir.resize(slash ? slash : 1);
  else dir = ".";
  const std::string cfg = (dir == "/" ? "" : dir) + "/device-identity";

  if (int fd = open(cfg.c_str(), O_RDONLY | O_CLOEXEC); fd >= 0) {
    char buf[2048];
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n > 0) {
      buf[n] = 0;
      for (char* line = buf; line && *line;) {
        char* nl = strchr(line, '\n');
        if (nl) *nl = 0;
        if (char* eq = strchr(line, '=')) {
          *eq = 0;
          apply(line, eq + 1);
        }
        line = nl ? nl + 1 : nullptr;
      }
    }
  }

  bool missing = !g_id.serial_number[0] || !g_id.mlb_serial[0];
  if (!g_id.serial_number[0]) random_serial_chars(g_id.serial_number, 10);
  if (!g_id.mlb_serial[0]) random_serial_chars(g_id.mlb_serial, 17);
  if (missing) {
    random_uuid(g_id.platform_uuid, sizeof g_id.platform_uuid);
    random_uuid(g_id.kern_uuid, sizeof g_id.kern_uuid);
    uint8_t base[6];
    random_bytes(base, sizeof base);
    base[0] = (base[0] & 0xfc) | 0x02;  // locally administered unicast
    memcpy(g_id.wifi_mac, base, 6);
    memcpy(g_id.bt_mac, base, 6);
    g_id.bt_mac[5] = static_cast<uint8_t>(base[5] ^ 0x01);
    memcpy(g_id.eth_mac, base, 6);
    g_id.eth_mac[5] = static_cast<uint8_t>(base[5] ^ 0x02);

    // Persist beside the root only when a real guest root exists.
    struct stat st{};
    std::string var_dir = std::string(root) + "/private/var";
    if (stat(var_dir.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) {
      char wmac[24], bmac[24], emac[24];
      format_mac(g_id.wifi_mac, wmac, sizeof wmac);
      format_mac(g_id.bt_mac, bmac, sizeof bmac);
      format_mac(g_id.eth_mac, emac, sizeof emac);
      char text[1024];
      int n = snprintf(text, sizeof text,
                       "marketing_name=%s\n"
                       "serial_number=%s\n"
                       "mlb_serial=%s\n"
                       "model_number=%s\n"
                       "region_info=%s\n"
                       "regulatory_model=%s\n"
                       "platform_uuid=%s\n"
                       "kern_uuid=%s\n"
                       "disk_gb=%llu\n"
                       "wifi_mac=%s\n"
                       "bt_mac=%s\n"
                       "eth_mac=%s\n",
                       g_id.marketing_name, g_id.serial_number, g_id.mlb_serial,
                       g_id.model_number, g_id.region_info, g_id.regulatory_model,
                       g_id.platform_uuid, g_id.kern_uuid,
                       static_cast<unsigned long long>(g_id.disk_bytes / (1000ULL * 1000ULL * 1000ULL)),
                       wmac, bmac, emac);
      if (n > 0 && n < static_cast<int>(sizeof text)) {
        std::string tmp = cfg + ".tmp";
        int out = open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (out >= 0) {
          ssize_t w = write(out, text, static_cast<size_t>(n));
          close(out);
          if (w == n) rename(tmp.c_str(), cfg.c_str());
          else unlink(tmp.c_str());
        }
      }
    }
  }
}

}  // namespace

const Identity& get() {
  if (g_loaded) return g_id;
  g_loaded = true;
  char hp[path::kMax];
  if (path::resolve("/System/Library/Caches/idroid/identity", true, hp) == 0) {
    int fd = open(hp, O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
      char buf[2048];
      ssize_t n = read(fd, buf, sizeof buf - 1);
      close(fd);
      if (n > 0) {
        buf[n] = 0;
        for (char* line = buf; line && *line;) {
          char* nl = strchr(line, '\n');
          if (nl) *nl = 0;
          if (char* eq = strchr(line, '=')) {
            *eq = 0;
            apply(line, eq + 1);
          }
          line = nl ? nl + 1 : nullptr;
        }
      }
    }
  }
  if (strncmp(g_id.machine, "iPhone", 6) != 0) {
    g_id.disk_bytes = 0;
  } else {
    load_or_create_device_identity();
  }
  if (!g_id.panel_width || !g_id.panel_height || !g_id.panel_ppi) {
    Identity phone;
    g_id.panel_width = phone.panel_width, g_id.panel_height = phone.panel_height, g_id.panel_ppi = phone.panel_ppi;
  }
  return g_id;
}

unsigned display_scale() { return g_scale; }

bool configure_display(const char* spec) {
  if (!phone()) return false;
  // PhoneDisplay rounds to even points from the stock aspect through 21:9.
  unsigned w, h, scale;
  if (sscanf(spec, "%4ux%4u@%1u", &w, &h, &scale) != 3) return false;
  for (unsigned points : {320u, 346u, 390u, 406u, 460u, 520u}) {
    if ((scale == 2 || scale == 3) && w == points * scale && h % (2 * scale) == 0 &&
        h >= 2 * ((points * 422 + 195) / 390) * scale && h <= 2 * ((points * 7 + 3) / 6) * scale) {
      char mode[32];
      snprintf(mode, sizeof mode, "%ux%u@%u", w, h, scale);
      if (strcmp(spec, mode)) continue;
      g_id.panel_width = w;
      g_id.panel_height = h;
      g_id.panel_ppi = (460 * w + 585) / 1170;
      g_scale = scale;
      return true;
    }
  }
  return false;
}

bool phone() { return strncmp(get().machine, "iPhone", 6) == 0; }
bool watch() { return strncmp(get().machine, "Watch", 5) == 0; }
bool mac() { return strncmp(get().machine, "Mac", 3) == 0; }

bool ios() { return phone() || strncmp(get().machine, "iPad", 4) == 0; }

}  // namespace idroid::identity
