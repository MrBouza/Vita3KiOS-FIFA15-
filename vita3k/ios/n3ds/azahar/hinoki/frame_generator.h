// Copyright 2026 Citra Emulator Project / Azahar Emulator Project
// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#pragma once

namespace Hinoki {

/// Apple's low-latency frame interpolation is there (iOS 26, supported device)
bool FrameGenerationSupported();
/// Gives the native Metal renderer its frame generator (once, at start-up)
void InstallFrameGenerator();
/// Loads the interpolation model on a background thread (once), so the first prepare is quick
void WarmUpFrameGeneration();

} // namespace Hinoki
