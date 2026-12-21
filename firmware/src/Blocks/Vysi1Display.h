#pragma once

// Vysi v1.0 LED display block (Docs/Modules and Blocks/LED Display.md).
//
// The block is split into parts, all included here in dependency order so it stays a single
// translation unit (the display class's out-of-line member definitions):
//   Vysi1Layout.h  block structs, the Vysi1Display class, layout/boot/field-write hooks
//   Vysi1Draw.h    the frame: decode the named render buffer, execute it, scan it out

#include "Blocks/Vysi1Layout.h"
#include "Blocks/Vysi1Draw.h"
