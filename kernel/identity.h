// SPDX-License-Identifier: GPL-3.0-or-later

// Which device the firmware in the root is for: what sysctl and the framebuffer report.
// fwprep writes it beside the IOKit registry (/System/Library/Caches/idroid/identity, lines
// of key=value) from the device tree and the root's SystemVersion.plist; a root without
// the file is the phone's (iPhone14,7 on iOS 27.2.1), as every root was before there was one.
#pragma once
#include <cstdint>

namespace idroid::identity {

struct Identity {
  char machine[32] = "iPhone14,7";      // hw.machine, hw.product
  char board[32] = "D27AP";             // hw.model, hw.target
  char target_type[32] = "D27";         // hw.targettype
  char hostname[32] = "iPhone-18-Pro";
  char os_build[32] = "24B156";         // kern.osversion
  char os_version[32] = "27.2.1";       // kern.osproductversion
  char kern_version[192] =
      "Darwin Kernel Version 27.2.0: Tue Oct 13 21:26:30 PDT 2026; root:xnu-13432.42.3~28/RELEASE_ARM64_T8110";
  uint32_t panel_width = 1170, panel_height = 2532, panel_ppi = 460;
  char marketing_name[48] = "iPhone 18 Pro";
  char serial_number[16] = "";
  char mlb_serial[24] = "";
  char model_number[16] = "MYW13";
  char region_info[16] = "LL/A";
  char regulatory_model[16] = "A3520";
  char platform_uuid[40] = "6B0E3C9A-1D27-4F2A-9C11-D27A00000001";
  char kern_uuid[40] = "2E2AB47B-9C29-3D5B-9F11-2F6E6C2C1A27";
  uint64_t disk_bytes = 256ULL * 1000 * 1000 * 1000;  // 256 GB nominal phone capacity
  uint8_t wifi_mac[6] = {0x02, 0xd2, 0x7a, 0x00, 0x00, 0x01};
  uint8_t bt_mac[6] = {0x02, 0xd2, 0x7a, 0x00, 0x00, 0x02};
  uint8_t eth_mac[6] = {0x02, 0xd2, 0x7a, 0x00, 0x00, 0x03};
};

// Optional phone display for this boot. The dimensions are backing pixels.
bool configure_display(const char* spec);
unsigned display_scale();

// Read once a process, from the root set at start.
const Identity& get();
// Whether the root is a phone's (the firmware iDroid was made for), a watch's, or a Mac's.
bool phone();
bool watch();
bool mac();
// Whether the root's system is iOS, a phone's or an iPad's (iPadOS): what the two have in
// common and a watch's has not (launchd's personas).
bool ios();

}  // namespace idroid::identity
