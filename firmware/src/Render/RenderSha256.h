#pragma once

// SHA-256 over bytes, in integers only (Docs/Services/Render.md, "Determinism": the harness names
// a picture by the hash of its RGBA bytes, so two runs can be compared without a display).
//
// The renderer's own code never hashes anything - the doc says the table carries no hash and a
// client that wants one computes it "in the same pass". This is that pass, for the harness.

#include <cstdint>

struct RenderSha256
{
	uint32_t State[8];
	uint8_t Block[64];
	uint32_t BlockLen;
	uint64_t TotalLen;

	RenderSha256()
	{
		static const uint32_t Initial[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
											0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
		for (uint8_t I = 0; I < 8; ++I)
			State[I] = Initial[I];
		BlockLen = 0;
		TotalLen = 0;
	}

	static uint32_t RotateRight(uint32_t Value, uint8_t Bits)
	{
		return (Value >> Bits) | (Value << (32 - Bits));
	}

	void Compress(const uint8_t *Chunk)
	{
		static const uint32_t K[64] = {
			0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
			0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
			0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
			0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
			0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
			0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
			0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
			0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
			0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb,
			0xbef9a3f7, 0xc67178f2};

		uint32_t W[64];
		for (uint8_t I = 0; I < 16; ++I)
			W[I] = ((uint32_t)Chunk[I * 4] << 24) | ((uint32_t)Chunk[I * 4 + 1] << 16) |
				   ((uint32_t)Chunk[I * 4 + 2] << 8) | (uint32_t)Chunk[I * 4 + 3];
		for (uint8_t I = 16; I < 64; ++I)
		{
			const uint32_t S0 = RotateRight(W[I - 15], 7) ^ RotateRight(W[I - 15], 18) ^ (W[I - 15] >> 3);
			const uint32_t S1 = RotateRight(W[I - 2], 17) ^ RotateRight(W[I - 2], 19) ^ (W[I - 2] >> 10);
			W[I] = W[I - 16] + S0 + W[I - 7] + S1;
		}

		uint32_t A = State[0], B = State[1], C = State[2], D = State[3];
		uint32_t E = State[4], F = State[5], G = State[6], H = State[7];
		for (uint8_t I = 0; I < 64; ++I)
		{
			const uint32_t S1 = RotateRight(E, 6) ^ RotateRight(E, 11) ^ RotateRight(E, 25);
			const uint32_t Ch = (E & F) ^ (~E & G);
			const uint32_t Temp1 = H + S1 + Ch + K[I] + W[I];
			const uint32_t S0 = RotateRight(A, 2) ^ RotateRight(A, 13) ^ RotateRight(A, 22);
			const uint32_t Maj = (A & B) ^ (A & C) ^ (B & C);
			const uint32_t Temp2 = S0 + Maj;
			H = G;
			G = F;
			F = E;
			E = D + Temp1;
			D = C;
			C = B;
			B = A;
			A = Temp1 + Temp2;
		}
		State[0] += A;
		State[1] += B;
		State[2] += C;
		State[3] += D;
		State[4] += E;
		State[5] += F;
		State[6] += G;
		State[7] += H;
	}

	void Update(const uint8_t *Data, uint32_t Bytes)
	{
		TotalLen += Bytes;
		for (uint32_t I = 0; I < Bytes; ++I)
		{
			Block[BlockLen++] = Data[I];
			if (BlockLen == 64)
			{
				Compress(Block);
				BlockLen = 0;
			}
		}
	}

	// Writes the 64-character lowercase hex digest and terminates it.
	void Final(char *Out)
	{
		static const char Hex[] = "0123456789abcdef";
		const uint64_t Bits = TotalLen * 8;
		const uint8_t Pad = 0x80;
		Update(&Pad, 1);
		const uint8_t Zero = 0;
		while (BlockLen != 56)
			Update(&Zero, 1);
		uint8_t Length[8];
		for (uint8_t I = 0; I < 8; ++I)
			Length[I] = (uint8_t)((Bits >> (56 - 8 * I)) & 0xFF);
		Update(Length, 8);
		for (uint8_t I = 0; I < 8; ++I)
		{
			for (uint8_t J = 0; J < 4; ++J)
			{
				const uint8_t Byte = (uint8_t)((State[I] >> (24 - 8 * J)) & 0xFF);
				Out[I * 8 + J * 2] = Hex[Byte >> 4];
				Out[I * 8 + J * 2 + 1] = Hex[Byte & 0xF];
			}
		}
		Out[64] = '\0';
	}
};

// The digest of a byte range, as 64 lowercase hex characters.
static inline void RenderSha256Hex(const uint8_t *Data, uint32_t Bytes, char *Out)
{
	RenderSha256 Hash;
	Hash.Update(Data, Bytes);
	Hash.Final(Out);
}
