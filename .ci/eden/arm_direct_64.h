// SPDX-License-Identifier: GPL-3.0-or-later
// Hinoki: a processor core for 64-bit games that runs their code almost as it is (see direct_jit.h)
#pragma once

#include <memory>

#include "core/arm/arm_interface.h"

namespace Core {

class System;

/// Null where it can't be used: another processor type, no memory for code, a debugger, or turned off
std::unique_ptr<ArmInterface> MakeArmDirect64(System& system, Kernel::KProcess* process, std::size_t core_index);

} // namespace Core
