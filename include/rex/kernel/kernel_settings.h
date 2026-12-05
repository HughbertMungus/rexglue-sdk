/**
 * @file        kernel/kernel_settings.h
 *
 * @copyright   Copyright (c) 2026 Tom Clay <tomc@tctechstuff.com>
 *              All rights reserved.
 *
 * @license     BSD 3-Clause License
 *              See LICENSE file in the project root for full license text.
 */

#pragma once

#include <string>

#include <rex/platform.h>
#include <rex/setting.h>
#include <rex/types.h>

namespace rex::kernel {

class REX_KERNEL_API KernelSettings final : public SettingOwner {
 public:
  REX_SETTING(bool, headless, false, "System dialogs answer at once without showing");
  REX_SETTING(u32, user_language, 1, "XLanguage ID, 0 follows the host language", kLockedInGame);
  REX_SETTING(u32, user_country, 103, "Console country code", kLockedInGame);
  REX_SETTING(u32, license_mask, 0, "Content license mask", kLockedInGame);
  REX_SETTING(std::string, command_line, "", "Arguments the title sees after default.xex",
              kLockedInGame);
  REX_SETTING(u32, signed_in_users, 1,
              "Local users signed in to profiles, 1 to 4. Users 2 to 4 get offline profiles "
              "for local split screen",
              Range{1, 4}, kLockedInGame);

  REX_SETTING(u32, yield_idle_sleep_us, 0,
              "When a guest thread keeps yielding back to back (an idle polling loop such as a "
              "job worker with no work), sleep it this long on a timer instead of yielding, so "
              "it stops spinning a core. 0 always yields");
  REX_SETTING(u32, yield_idle_streak, 32,
              "Back-to-back yields (each within yield_idle_gap_us of the last) before "
              "yield_idle_sleep_us applies");
  REX_SETTING(u32, yield_idle_gap_us, 50,
              "Longest time between two polls (yields, or zero-timeout waits that time out) that "
              "still counts them as back to back");
  REX_SETTING(u32, wait_poll_sleep_us, 0,
              "When a guest thread keeps polling an object with zero-timeout waits that time out "
              "(back to back, as yield_idle_streak counts them), sleep it this long before "
              "returning the timeout. 0 never sleeps");
  REX_SETTING(std::string, debug_text_encoding, "utf8",
              "Encoding of narrow debug text of the title", Allowed("utf8", "shift_jis"));

  KernelSettings();
};

}  // namespace rex::kernel
