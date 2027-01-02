#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "../Build/forge_sm.c"

static struct {
    char name[8];
    State state;
} module = { .name = "sm:" };
static U32 tls[64];
static U64 x[2];
static U32 call(U32 svc, U32 handle) {
    x[0] = handle;
    assert(forge_sm(x, tls, &module.state, svc, (U64)&module));
    return (U32)x[0];
}
static U32 connect_sm(void) {
    x[1] = (U64)module.name;
    assert(call(Connect,0) == 0);
    return (U32)x[1];
}
static void request(U32 kind, U32 cmd, U32 a, U32 b, U32 pid) {
    memset(tls, 0, sizeof(tls));
    tls[0] = kind;
    tls[1] = (pid << 31) | (kind == 5 ? 8 : 10);
    tls[2] = pid;
    U32 i = pid ? 8 : 4;
    tls[i] = 0x49434653;
    tls[i+2] = cmd;
    tls[i+4] = a;
    tls[i+5] = b;
}
static U32 send_msg(U32 h) {
    assert(call(Send,h) == 0);
    assert(tls[4] == 0x4f434653);
    return tls[6];
}
int main(void) {
    x[1] = 0;
    assert(call(Connect,0) == KERNEL(102) && x[1] == 0);
    module.name[0] = 'x';
    x[1] = (U64)module.name;
    assert(call(Connect,0) == KERNEL(121));
    module.name[0] = 's';
    U32 sm = connect_sm(), other = connect_sm();
    assert(sm && sm != other);
    request(5,3,0,0,0);
    assert(!send_msg(sm) && !tls[8]);
    request(4,0,0,0,1);
    assert(!send_msg(sm));
    request(4,1,0x6d7061,0,0);
    assert(send_msg(other) != 0);
    request(4,1,0x787878,0,0);
    assert(send_msg(sm) == SM(8) && !tls[3]);
    request(4,1,0x6d7061,0,0);
    assert(!send_msg(sm) && tls[2] == 32 && (tls[1] >> 31));
    U32 apm = tls[3];
    request(4,0,0,0,0);
    assert(!send_msg(apm));
    U32 session = tls[3];
    request(4,0,1,42,0);
    assert(!send_msg(session));
    request(4,1,1,0,0);
    assert(!send_msg(session) && tls[8] == 42);
    request(4,1,0,0,0);
    tls[1] = 1023;
    assert(call(Send,sm) == KERNEL(115));
    request(4,0,0,0,1);
    tls[8] = 0;
    assert(call(Send,sm) == KERNEL(115));
    request(4,4,0,0,1);
    assert(!send_msg(sm));
    request(4,1,0x6d7061,0,0);
    assert(send_msg(sm) != 0);
    assert(!call(Close,sm));
    U32 replacement = connect_sm();
    assert(replacement != sm && call(Send,sm) == KERNEL(114));
    x[0] = 0;
    assert(forge_sm(x,tls,&module.state,Send,(U64)&module) && x[0] == KERNEL(114));
    x[0] = 23;
    assert(!forge_sm(x,tls,&module.state,Send,(U64)&module) && x[0] == 23);
    assert(!forge_sm(x,tls,&module.state,Close,(U64)&module) && x[0] == 23);
    for (unsigned i=4;i<Slots;i++) assert(connect_sm());
    x[1] = (U64)module.name;
    assert(call(Connect,0) == KERNEL(105));
    puts("libnx SM: port, CMIF, session isolation, APM, invalid requests and exhaustion passed");
}
