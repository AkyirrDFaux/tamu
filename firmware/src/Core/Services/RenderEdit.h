#pragma once

// The script machine's four render editing instructions (Docs/Services/Script.md, the Service
// rows 0x9000-0x9300) and why one can be refused.
//
// They are the renderer's editing operations reached from a script: each names a buffer INDEX, a
// HANDLE and - for read and write - an operand WORD offset, never a byte address. The store that
// implements them is Render/RenderStore.h; the interpreter that pops their operands is
// Core/Services/ScriptInterp.h. This header is the contract between the two, so neither has to
// include the other's world.
//
// The values of ScrRenderOp are the interpreter's own dispatch order, not a wire code: nothing in
// this header crosses a packet.
enum ScrRenderOp : uint8_t
{
	ScrRenderRead = 0,  // index, handle, word offset -> the operand word
	ScrRenderWrite = 1, // index, handle, word offset, value -> 1
	ScrRenderPush = 2,  // index, behind handle, instruction words -> the new handle
	ScrRenderPull = 3,  // index, handle -> 1 when it was removed, 0 when it was not there
};

// Why an operation was refused. The instruction table's fault column names them: LINK when the
// index, the handle or the operand-word offset is not one the buffer holds (or the pushed
// instruction's handle cannot be placed), and OPERAND when the instruction does not fit the
// buffer. ScrRenderOk is the only success value.
#define SCR_RENDER_OK 0
#define SCR_RENDER_LINK 1
#define SCR_RENDER_OPERAND 2

// One editing operation, as ScrWorld::Render holds it. `Index`, `Handle` and `Word` are cells and
// are NOT narrowed here: the store refuses a value its space cannot hold, so an out-of-range cell
// is the same named refusal as one the buffer does not carry. `Value` is the word a Write stamps,
// `Instruction`/`Length` the bytes a Push hands over (the caller emptied for the other three),
// and `Out` the word a Read answers, the handle a Push allocated, or 1/0 for a Pull. `Cause` is
// one of the SCR_RENDER_* values and is SCR_RENDER_OK on success.
typedef bool (*ScrRenderFn)(void *Ctx, uint8_t Op, uint32_t Index, uint32_t Handle, uint32_t Word,
							uint32_t Value, const uint8_t *Instruction, uint16_t Length,
							uint32_t *Out, uint8_t &Cause);
