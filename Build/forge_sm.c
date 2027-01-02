// Standalone libnx guest IPC. Compiled ahead of time with no host imports.
// The caller supplies a guest register frame, the current thread's Horizon
// command area and per-module state. Never use the iOS thread area for IPC.
typedef unsigned int U32;
typedef unsigned long long U64;
typedef unsigned char Byte;
#define INLINE static inline __attribute__((always_inline))
#define KERNEL(n) (((n) << 9) | 1u)
#define SM(n) (((n) << 9) | 21u)
#define TAG 0x4e580000u
enum { Free, NewClient, Client, Apm, Session };
enum { Connect = 0x1f, Send = 0x21, Close = 0x16 };
enum { Slots = 16 };
typedef struct {
    U32 slots[Slots];  // generation and service type
    U32 config[2];
} State;
_Static_assert(sizeof(State) <= 128, "guest state exceeds reserved BSS");
#define LOAD(p) __atomic_load_n((p), __ATOMIC_ACQUIRE)
#define CAS(p, old, next) __atomic_compare_exchange_n((p), &(old), (next), 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)

INLINE U32 open_session(State *s, U32 type) {
    for (U32 i = 0; i < Slots; ++i) {
        U32 old = LOAD(&s->slots[i]);
        if (old & 15) continue;
        U32 next = ((old + 16) & 0xfff0u) | type;
        if (CAS(&s->slots[i], old, next))
            return TAG | (next & 0xfff0u) | i;
    }
    return 0;
}

// Write an aligned CMIF reply, optionally transferring one handle via HIPC.
INLINE void reply(volatile U32 *tls, U32 result, U32 moved, U32 value) {
    tls[0] = 0;
    tls[1] = 9u | (moved ? 0x80000000u : 0);
    tls[2] = moved ? 1u << 5 : 0;
    tls[3] = moved;
    tls[4] = 0x4f434653; // SFCO
    tls[5] = 0;
    tls[6] = result;
    tls[7] = 0;
    tls[8] = value;
    for (U32 i = 9; i < 13; ++i) tls[i] = 0;
}

INLINE U32 dispatch(State *s, U32 *slot, U32 entry, volatile U32 *tls) {
    if (!tls) return KERNEL(115);
    U32 type = entry & 15, kind = tls[0], flags = tls[1];
    if (kind == 2 && flags == 0) return 0; // HIPC close, followed by svcCloseHandle
    if (kind != 4 && kind != 5 && kind != 6 && kind != 7) return KERNEL(33);
    // SM and APM take no buffer, static or handle descriptors. The PID
    // descriptor moves the data start from word 2 to word 5 before alignment.
    U32 pid = flags >> 31, words = flags & 1023;
    U32 start = pid ? 5 : 2, off = (start + 3) & ~3u;
    if ((flags & 0x7ffffc00u) || (pid && tls[2] != 1) ||
        words < 8 || words > 64 - start || tls[off] != 0x49434653)
        return KERNEL(115);
    U32 cmd = tls[off + 2], rc = KERNEL(33), moved = 0, value = 0;
    volatile U32 *in = tls + off + 4;
    if (kind == 5 || kind == 7) {
        if (cmd == 3) rc = 0; // QueryPointerBufferSize: no pointer buffers
    } else if (type == NewClient || type == Client) {
        if ((cmd == 0 || cmd == 4) && pid && words >= 10) {
            U32 updated = (entry & ~15u) | (cmd == 0 ? Client : NewClient);
            rc = CAS(slot, entry, updated) ? 0 : KERNEL(114);
        } else if (type != Client) {
            rc = SM(2);
        } else if (cmd == 1 && words >= 10) {
            // Only return a real, routable service. An unknown service must
            // not leave the request buffer looking like a successful reply.
            if (in[0] == 0x006d7061 && in[1] == 0) { // apm
                moved = open_session(s, Apm);
                rc = moved ? 0 : KERNEL(105);
            } else {
                rc = SM(8);
            }
        }
    } else if (type == Apm) {
        if (cmd == 0) {
            moved = open_session(s, Session);
            rc = moved ? 0 : KERNEL(105);
        } else if (cmd == 1) {
            rc = 0; // Handheld performance mode
        }
    } else if (type == Session && words >= 9) {
        U32 mode = in[0];
        if (mode >= 2) return KERNEL(115);
        if (cmd == 0 && words >= 10) {
            __atomic_store_n(&s->config[mode], in[1], __ATOMIC_RELEASE);
            rc = 0;
        } else if (cmd == 1) {
            value = LOAD(&s->config[mode]);
            rc = 0;
        }
    }
    reply(tls, rc, moved, value);
    return 0;
}

// Return zero only to delegate a non-virtual handle to the regular host.
U32 forge_sm(U64 *regs, volatile U32 *tls, State *s, U32 svc, U64 base) {
    if (svc == Connect) {
        U64 addr = regs[1];
        regs[1] = 0;
        // libnx stores the literal "sm:" in the main image. Do not follow
        // untrusted pointers outside that image when resolving the port.
        if (addr < base || addr > (U64)s - 4) {
            regs[0] = KERNEL(102);
            return 1;
        }
        const Byte *name = (const Byte *)addr;
        if (name[0] != 's' || name[1] != 'm' || name[2] != ':' || name[3] != 0) {
            regs[0] = KERNEL(121);
            return 1;
        }
        regs[1] = open_session(s, NewClient);
        regs[0] = regs[1] ? 0 : KERNEL(105);
        return 1;
    }
    U32 h = (U32)regs[0];
    // A NULL service handle is never a valid HIPC session. The generic
    // host's placeholder SendSyncRequest currently reports success for it;
    // that falsely advances libnx initialization with an invalid reply.
    if (svc == Send && h == 0) {
        regs[0] = KERNEL(114); // InvalidHandle
        return 1;
    }
    if ((h & 0xffff0000u) != TAG || (svc != Send && svc != Close)) return 0;
    U32 *slot = &s->slots[h & 15], entry = LOAD(slot);
    U32 rc = KERNEL(114);
    if ((entry & 15) && !((entry ^ h) & 0xfff0u)) {
        if (svc == Close) {
            if (CAS(slot, entry, entry & ~15u)) rc = 0;
        } else {
            rc = dispatch(s, slot, entry, tls);
        }
    }
    regs[0] = rc;
    return 1;
}
