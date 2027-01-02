// Standalone libnx guest IPC. Compiled ahead of time with no host imports.
// The caller supplies a guest register frame, the current thread's Horizon
// command area and per-module state. Never use the iOS thread area for IPC.
typedef unsigned int U32;
typedef unsigned long long U64;
typedef unsigned char Byte;
#define INLINE static inline __attribute__((always_inline))
#define FORGE_KERNEL(n) (((n) << 9) | 1u)
#define SM(n) (((n) << 9) | 21u)
#define TAG 0x4e580000u
enum { Free, NewClient, Client, Apm, Session, Applet, Domain, MessageEvent, Fs, FsDomain, Hid, HidResource, HidMemory, TimeService, ClockService, ZoneService, EventWriter, EventReader, ForgeAudioManager, ForgeAudioStream, ViRoot, ViDisplay, ViBinder, NvDriver, RenderManager, RenderStream, TransferObject, SysLanguage, LocalAccount, RandomService };
enum { Connect = 0x1f, Send = 0x21, Close = 0x16 };
enum { Slots = 32 };
typedef struct {
    U32 slots[Slots];  // generation and service type
    U32 config[2];
    U64 io; // iOS service adapter installed by the app before CRT startup
} State;
_Static_assert(__builtin_offsetof(State,io)==136, "NRO startup ABI");
typedef U32 (*Adapter)(State *, U64 *, volatile U32 *, U32);
_Static_assert(sizeof(State) <= 192, "guest state exceeds reserved BSS");
#define LOAD(p) __atomic_load_n((p), __ATOMIC_ACQUIRE)
#define CAS(p, old, next) __atomic_compare_exchange_n((p), &(old), (next), 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)

INLINE U32 open_session(State *s, U32 type) {
    for (U32 i = 0; i < Slots; ++i) {
        U32 old = LOAD(&s->slots[i]);
        if (old & 31) continue;
        U32 next = ((old + 32) & 0xffe0u) | type;
        if (CAS(&s->slots[i], old, next))
            return TAG | (next & 0xffe0u) | i;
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

// Single foreground application. Upper slot bits hold live domain objects
// and per-session policy. A generation change invalidates all child objects.
enum { Root=1, Proxy, Common, Self, Window, Audio, Display, Functions, Creator, Debug };
#define LIVE(id) (1u << (16+(id)))
#define FOREGROUND (1u << 27)
#define RUNNING (1u << 28)

INLINE U32 domain(State *s, U32 *slot, U32 entry, volatile U32 *tls,
                  U32 off, U32 words, U32 desc) {
    U32 header = tls[off], id = tls[off+1], size = header >> 16;
    if (!id || id > Debug || !(entry & LIVE(id))) return FORGE_KERNEL(114);
    if (header == 2 && !desc && words == 8) {
        if (!CAS(slot, entry, entry & ~LIVE(id))) return FORGE_KERNEL(114);
        tls[0] = tls[1] = 0;
        return 0;
    }
    if ((header & 65535) != 1 || size < 16 || size > (words-8)*4 ||
        tls[off+4] != 0x49434653) return FORGE_KERNEL(115);
    U32 cmd = tls[off+6], child = 0, value = 0, copy = 0, next = entry;
    U32 rc = FORGE_KERNEL(33);
    if (id == Root && cmd == 0) {
        // OpenApplicationProxy requires PID and a copy of CUR_PROCESS_HANDLE.
        if (desc != 3 || tls[5] != 0xffff8001u || size != 24) return FORGE_KERNEL(115);
        child = Proxy;
    } else if (desc) return FORGE_KERNEL(115);
    else if (id == Proxy) {
        if (cmd <= 4) child = Common + cmd;
        else if (cmd == 20) child = Functions;
        else if (cmd == 11) child = Creator;
        else if (cmd == 1000) child = Debug;
    } else if (id == Common) {
        if (cmd == 0) {
            copy = open_session(s, MessageEvent);
            rc = copy ? 0 : FORGE_KERNEL(105);
        } else if (cmd == 1) rc = 0x680; // empty AM queue
        else if (cmd == 5 || cmd == 6 || cmd == 9) {
            value = cmd == 9; // handheld, normal performance, in focus
            rc = 0;
        }
    } else if (id == Window && cmd == 1) {
        value = 1; // stable resource user ID for this guest process
        rc = 0;
    } else if (id == Window && cmd == 10) {
        next |= FOREGROUND;
        rc = 0;
    } else if (id == Functions && cmd == 40 && (entry & FOREGROUND)) {
        value = !(entry & RUNNING);
        next |= RUNNING;
        rc = 0;
    } else if (id == Self && cmd == 40) {
        value=1; rc=0; // single managed application layer
    } else if (id == Self && (cmd == 11 || cmd == 12 || cmd == 13 || cmd == 16)) {
        if (size < (cmd == 13 ? 19u : 17u)) return FORGE_KERNEL(115);
        U32 input = tls[off+8];
        if (cmd == 13) {
            if (input & 0xfefefeu) return FORGE_KERNEL(115);
            // Focus policy is inert while this single app stays in focus.
        } else {
            U32 bit = 1u << (cmd == 16 ? 31 : 29 + cmd - 11);
            next = (input & 1) ? entry | bit : entry & ~bit;
        }
        rc = 0;
    }
    if (child) {
        if (entry & LIVE(child)) return FORGE_KERNEL(105);
        next |= LIVE(child);
        rc = 0;
    }
    if (next != entry && !CAS(slot, entry, next)) return FORGE_KERNEL(114);
    tls[0] = 0;
    tls[1] = 14u | (copy ? 0x80000000u : 0);
    tls[2] = copy ? 2 : 0;
    tls[3] = copy;
    tls[4] = child != 0;
    tls[5] = tls[6] = tls[7] = 0;
    tls[8] = 0x4f434653;
    tls[9] = 0;
    tls[10] = rc;
    tls[11] = 0;
    tls[12] = child ? child : value;
    tls[13] = tls[14] = tls[15] = 0;
    if (copy) tls[16] = tls[17] = 0;
    return 0;
}

INLINE U32 dispatch(State *s, U32 *slot, U32 entry, volatile U32 *tls) {
    if (!tls) return FORGE_KERNEL(115);
    U32 type = entry & 31, kind = tls[0], flags = tls[1];
    if (type == MessageEvent) return FORGE_KERNEL(114);
    if (kind == 2 && flags == 0) return 0; // HIPC close, followed by svcCloseHandle
    if (kind != 4 && kind != 5 && kind != 6 && kind != 7) return FORGE_KERNEL(33);
    // SM and APM take no buffer, static or handle descriptors. The PID
    // descriptor moves the data start from word 2 to word 5 before alignment.
    U32 pid = flags >> 31, words = flags & 1023;
    if (type == Domain && (kind == 4 || kind == 6)) {
        U32 desc = pid ? tls[2] : 0;
        if ((flags & 0x7ffffc00u) || (pid && desc != 3) ||
            words < 8 || words > (pid ? 58u : 62u)) return FORGE_KERNEL(115);
        return domain(s,slot,entry,tls,pid ? 8 : 4,words,desc);
    }
    U32 start = pid ? 5 : 2, off = (start + 3) & ~3u;
    if ((flags & 0x7ffffc00u) || (pid && tls[2] != 1) ||
        words < 8 || words > 64 - start || tls[off] != 0x49434653)
        return FORGE_KERNEL(115);
    U32 cmd = tls[off + 2], rc = FORGE_KERNEL(33), moved = 0, value = 0;
    volatile U32 *in = tls + off + 4;
    if (kind == 5 || kind == 7) {
        if (cmd == 0 && type == Applet && !pid) {
            U32 next = (entry & 0xffe0u) | Domain | LIVE(Root);
            if (!CAS(slot,entry,next)) return FORGE_KERNEL(114);
            value = Root;
            rc = 0;
        }
        if (cmd == 3) rc = 0; // QueryPointerBufferSize: no pointer buffers
    } else if (type == NewClient || type == Client) {
        if ((cmd == 0 || cmd == 4) && pid && words >= 10) {
            U32 updated = (entry & ~31u) | (cmd == 0 ? Client : NewClient);
            rc = CAS(slot, entry, updated) ? 0 : FORGE_KERNEL(114);
        } else if (type != Client) {
            rc = SM(2);
        } else if (cmd == 1 && words >= 10) {
            // Only return a real, routable service. An unknown service must
            // not leave the request buffer looking like a successful reply.
            if (in[0] == 0x006d7061 && in[1] == 0) { // apm
                moved = open_session(s, Apm);
                rc = moved ? 0 : FORGE_KERNEL(105);
            } else if (in[0] == 0x6c707061 && in[1] == 0x454f7465) {
                moved = open_session(s, Applet);
                rc = moved ? 0 : FORGE_KERNEL(105);
            } else if (s->io && in[0]==0x6f647561 && in[1]==0x753a7475) { // audout:u
                moved=open_session(s,ForgeAudioManager);
                rc=moved?0:FORGE_KERNEL(105);
            } else if (s->io && in[0]==0x656d6974 && in[1]==0x753a) { // time:u
                moved = open_session(s,TimeService);
                rc = moved ? 0 : FORGE_KERNEL(105);
            } else if (s->io && ((in[0] == 0x2d707366 && in[1] == 0x00767273) ||
                                 (in[0] == 0x00646968 && !in[1]))) {
                moved = open_session(s, in[1] ? Fs : Hid);
                rc = moved ? 0 : FORGE_KERNEL(105);
            } else {
                rc = SM(8);
            }
        }
    } else if (type == Apm) {
        if (cmd == 0) {
            moved = open_session(s, Session);
            rc = moved ? 0 : FORGE_KERNEL(105);
        } else if (cmd == 1) {
            rc = 0; // Handheld performance mode
        }
    } else if (type == Session && words >= 9) {
        U32 mode = in[0];
        if (mode >= 2) return FORGE_KERNEL(115);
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
    if (s->io && svc != Connect && ((Adapter)s->io)(s,regs,tls,svc)) return 1;
    if (svc == Connect) {
        U64 addr = regs[1];
        regs[1] = 0;
        // libnx stores the literal "sm:" in the main image. Do not follow
        // untrusted pointers outside that image when resolving the port.
        if (addr < base || addr > (U64)s - 4) {
            regs[0] = FORGE_KERNEL(102);
            return 1;
        }
        const Byte *name = (const Byte *)addr;
        if (name[0] != 's' || name[1] != 'm' || name[2] != ':' || name[3] != 0) {
            regs[0] = FORGE_KERNEL(121);
            return 1;
        }
        regs[1] = open_session(s, NewClient);
        regs[0] = regs[1] ? 0 : FORGE_KERNEL(105);
        return 1;
    }
    U32 h = (U32)regs[0];
    // A NULL service handle is never a valid HIPC session. The generic
    // host's placeholder SendSyncRequest currently reports success for it;
    // that falsely advances libnx initialization with an invalid reply.
    if (svc == Send && h == 0) {
        regs[0] = FORGE_KERNEL(114); // InvalidHandle
        return 1;
    }
    if ((h & 0xffff0000u) != TAG || (svc != Send && svc != Close)) return 0;
    U32 *slot = &s->slots[h & (Slots-1)], entry = LOAD(slot);
    U32 rc = FORGE_KERNEL(114);
    if ((entry & 31) && !((entry ^ h) & 0xffe0u)) {
        if (svc == Close) {
            if (CAS(slot, entry, entry & 0xffe0u)) rc = 0;
        } else {
            rc = dispatch(s, slot, entry, tls);
        }
    }
    regs[0] = rc;
    return 1;
}
