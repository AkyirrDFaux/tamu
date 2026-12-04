#pragma once

#include <cstdint>

#include "Core/Functions/Packet.h" // MAX_FRAG_CONTENT_SIZE / MAX_FRAG_WORD_BYTES

// Where a streamed script reply is cut into fragments (t_fa415c42).
//
// CID 0 and CID 5 are answered with a byte count and a byte reader (ScriptManage.h ReplyLength /
// ReplyByte) instead of a buffer, so the device layer renders them straight into the transmit frame
// one fragment at a time, and the reply never exists whole anywhere in RAM. The cut is therefore the
// one place where a reply's bytes can be lost, repeated or shifted without any field of the reply
// itself being wrong - which is why it is a header the native suite can drive, rather than six
// lines inside the device's send path.
//
// The two streams do not share a fragment size: the slot map is a u16-per-slot word stream
// (MAX_FRAG_WORD_BYTES, a whole number of words, so no entry is ever halved across fragments), and
// CID 5 mixes widths and so uses the full content size (MAX_FRAG_CONTENT_SIZE).
struct ScrReplySplit
{
    uint16_t Cap;   // content bytes one fragment may carry
    uint16_t Frags; // fragments this reply goes out in (always at least one)
};

inline ScrReplySplit ScrReplySplitFor(uint16_t Total, bool WordStream)
{
    const uint16_t Cap = WordStream ? (uint16_t)MAX_FRAG_WORD_BYTES : (uint16_t)MAX_FRAG_CONTENT_SIZE;
    uint16_t Frags = (uint16_t)((Total + Cap - 1u) / Cap);
    if (Frags == 0) Frags = 1; // a zero-length reply is still one (empty) frame
    return ScrReplySplit{Cap, Frags};
}

inline uint16_t ScrReplyFragOffset(const ScrReplySplit &Split, uint16_t Frag)
{
    return (uint16_t)(Frag * Split.Cap);
}

// The content bytes fragment `Frag` carries: a full Cap except for the last one. A call with a
// fragment past the plan answers 0 rather than reading the reply backwards.
inline uint16_t ScrReplyFragLen(const ScrReplySplit &Split, uint16_t Total, uint16_t Frag)
{
    const uint16_t Off = ScrReplyFragOffset(Split, Frag);
    if (Off >= Total) return 0;
    const uint16_t Rest = (uint16_t)(Total - Off);
    return Rest > Split.Cap ? Split.Cap : Rest;
}
