/* SPDX-License-Identifier: (GPL-2.0-only OR BSD-2-Clause) */
/*
 * jhash2: Bob Jenkins' lookup3 (public domain), as in the Linux kernel's
 * include/linux/jhash.h. Shared by the BPF programs and host tools;
 * internal/jhash is the Go twin and must stay bit-for-bit identical.
 *
 * The includer provides __u32 (vmlinux.h or linux/types.h in BPF,
 * stdint.h in host tools).
 */
#ifndef AURYN_JHASH_H
#define AURYN_JHASH_H

#define AURYN_JHASH_INITVAL 0xdeadbeef

static inline __u32 auryn_rol32(__u32 word, unsigned int shift)
{
	return (word << (shift & 31)) | (word >> ((-shift) & 31));
}

#define auryn_jhash_mix(a, b, c)                                               \
	{                                                                      \
		a -= c; a ^= auryn_rol32(c, 4);  c += b;                       \
		b -= a; b ^= auryn_rol32(a, 6);  a += c;                       \
		c -= b; c ^= auryn_rol32(b, 8);  b += a;                       \
		a -= c; a ^= auryn_rol32(c, 16); c += b;                       \
		b -= a; b ^= auryn_rol32(a, 19); a += c;                       \
		c -= b; c ^= auryn_rol32(b, 4);  b += a;                       \
	}

#define auryn_jhash_final(a, b, c)                                             \
	{                                                                      \
		c ^= b; c -= auryn_rol32(b, 14);                               \
		a ^= c; a -= auryn_rol32(c, 11);                               \
		b ^= a; b -= auryn_rol32(a, 25);                               \
		c ^= b; c -= auryn_rol32(b, 16);                               \
		a ^= c; a -= auryn_rol32(c, 4);                                \
		b ^= a; b -= auryn_rol32(a, 14);                               \
		c ^= b; c -= auryn_rol32(b, 24);                               \
	}

/* Callers pass a constant length so the loop unrolls for the verifier. */
static inline __u32 auryn_jhash2(const __u32 *k, __u32 length, __u32 initval)
{
	__u32 a, b, c;

	a = b = c = AURYN_JHASH_INITVAL + (length << 2) + initval;

	while (length > 3) {
		a += k[0];
		b += k[1];
		c += k[2];
		auryn_jhash_mix(a, b, c);
		length -= 3;
		k += 3;
	}

	switch (length) {
	case 3:
		c += k[2];
		/* fallthrough */
	case 2:
		b += k[1];
		/* fallthrough */
	case 1:
		a += k[0];
		auryn_jhash_final(a, b, c);
		break;
	case 0:
		break;
	}
	return c;
}

#endif /* AURYN_JHASH_H */
