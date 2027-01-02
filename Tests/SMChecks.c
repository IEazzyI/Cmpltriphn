#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "../Build/forge_sm.c"
#define FORGE_TEST
#include "../Build/ForgeIO.m"

static struct {
    char name[8];
    State state;
} module = { .name = "sm:" };
static U32 tls[64];
static U64 x[4];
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
static void prepare_domain(U32 id, U32 cmd, U32 bytes, U32 arg) {
    memset(tls,0,sizeof(tls));
    U32 i = id == Root ? 8 : 4;
    tls[0] = 4;
    tls[1] = 12 + (bytes+3)/4;
    if (id == Root) {
        tls[1] |= 0x80000000;
        tls[2] = 3;
        tls[5] = 0xffff8001;
    }
    tls[i] = 1 | ((16+bytes)<<16);
    tls[i+1] = id;
    tls[i+4] = 0x49434653;
    tls[i+6] = cmd;
    tls[i+8] = arg;
}
static U32 am(U32 h,U32 id,U32 cmd,U32 bytes,U32 arg) {
    prepare_domain(id,cmd,bytes,arg);
    assert(!call(Send,h) && tls[8]==0x4f434653 && !tls[10]);
    return tls[12];
}
static void check_am(U32 sm) {
    request(4,1,0x6c707061,0x454f7465,0);
    assert(!send_msg(sm) && tls[2]==32);
    U32 h = tls[3];
    request(5,0,0,0,0);
    assert(!send_msg(h) && tls[8]==1);
    prepare_domain(1,0,8,0);
    tls[5] = 0;
    assert(call(Send,h)==KERNEL(115));
    U32 proxy = am(h,1,0,8,0);
    assert(proxy && tls[4]==1);
    U32 funcs = am(h,proxy,20,0,0);
    assert(am(h,proxy,11,0,0));
    U32 common = am(h,proxy,0,0,0);
    U32 self = am(h,proxy,1,0,0);
    U32 window = am(h,proxy,2,0,0);
    assert(am(h,window,1,0,0)==1 && !tls[13]);
    assert(am(h,proxy,3,0,0) && am(h,proxy,4,0,0) && am(h,proxy,1000,0,0));
    am(h,common,0,0,0);
    U32 event = tls[3];
    assert(event && tls[2]==2 && call(Send,event)==KERNEL(114));
    x[1]=(U64)&event; x[2]=1; x[3]=0;
    assert(call(0x18,0)==KERNEL(117));
    focus(1);
    assert(!call(0x18,0));
    assert(am(h,common,1,0,0)==15 && !am(h,common,9,0,0));
    focus(0);
    assert(am(h,common,1,0,0)==15);
    assert(am(h,common,9,0,0)==1);
    am(h,window,10,0,0);
    am(h,self,13,3,0x10001);
    am(h,self,16,1,1);
    assert(am(h,funcs,40,0,0)==1);
    assert(!am(h,common,5,0,0) && !am(h,common,6,0,0));
    am(h,self,11,1,1);
    am(h,self,12,1,1);
    prepare_domain(common,1,0,0);
    assert(!call(Send,h) && tls[10]==0x680);
    prepare_domain(common,999,0,0);
    assert(!call(Send,h) && tls[10]==KERNEL(33));
    prepare_domain(self,13,3,0);
    tls[1]=8;
    assert(call(Send,h)==KERNEL(115));
    prepare_domain(common,0,0,0);
    tls[4]=2;
    tls[1]=8;
    assert(!call(Send,h));
    prepare_domain(common,9,0,0);
    assert(call(Send,h)==KERNEL(114));
    assert(!call(Close,h) && !call(Close,event));
}
static void check_io(U32 sm) {
    request(4,1,0x656d6974,0x753a,0);
    assert(!send_msg(sm));
    U32 clockRoot=tls[3], clocks[5];
    for (unsigned i=0;i<5;i++) {
        request(4,i,0,0,0); assert(!send_msg(clockRoot));
        clocks[i]=tls[3];
    }
    request(4,0,0,0,0);
    assert(!send_msg(clocks[0]) && tls[8]>1600000000);
    request(4,101,0,0,0);
    assert(!send_msg(clocks[3]) && tls[8]==0x010107b2 && tls[12]==0x435455);
    for (unsigned i=0;i<5;i++) assert(!call(Close,clocks[i]));
    assert(!call(Close,clockRoot));
    char path[]="/tmp/forge-test-XXXXXX";
    int fd=mkstemp(path);
    assert(fd>=0);
    U64 head[4]={0,37,52,2};
    memcpy(head,"DMROMFS1",8);
    Node nodes[]={{1,1,0,0,0,0},{32,5,0,4,1,0}};
    assert(write(fd,head,32)==32 && write(fd,"hello",5)==5 &&
           write(fd,nodes,48)==48 && write(fd,"data",4)==4);
    close(fd);
    assert(!setenv("DM_ROMFS",path,1));
    request(4,1,0x2d707366,0x00767273,0);
    assert(!send_msg(sm));
    U32 fs=tls[3];
    request(5,0,0,0,0);
    assert(!send_msg(fs) && tls[8]==1);
    prepare_domain(1,1,8,0);
    tls[2]=1; tls[5]=0;
    assert(!call(Send,fs) && !tls[10]);
    request(5,2,0,0,0);
    assert(!send_msg(fs));
    U32 clone=tls[3];
    memset(tls,0,sizeof(tls));
    tls[0]=4; tls[1]=12; tls[4]=0x100001; tls[5]=1; tls[8]=0x49434653; tls[10]=18;
    assert(!call(Send,clone) && !tls[10] && tls[12]==2);
    unlink(path);
    assert(lookup("/../data")==-1 && lookup("/data")==1 && lookup("/missing")==-1);
    U32 dir=0, filter=3; U64 total=0;
    assert(!fs_call(2,9,&filter,4,0,(U64)"/",2,1,&dir,&total));
    assert(am(clone,dir,1,0,0)==1);
    Byte row[0x310];
    assert(!fs_call(dir,0,NULL,0,0,(U64)row,sizeof(row),2,&filter,&total));
    assert(total==1 && !strcmp((char *)row,"data") && row[0x304]==1 && row[0x308]==5);
    total=0;
    assert(!fs_call(dir,0,NULL,0,0,(U64)row,sizeof(row),2,&filter,&total) && !total);
    char name[]="/data", buf[8]={0};
    U32 child=0, mode=1;
    U64 count=0;
    assert(!fs_call(2,8,&mode,4,0,(U64)name,sizeof(name),1,&child,&count));
    assert(child>=3);
    assert(am(clone,child,4,0,0)==5);
    U32 args[6]={0,0,1,0,7,0};
    assert(!fs_call(child,0,args,24,0,(U64)buf,7,2,&mode,&count));
    assert(count==4 && !strcmp(buf,"ello"));
    assert(fs_call(child,0,args,24,0,(U64)buf,1,2,&mode,&count));
    prepare_domain(child,0,0,0); tls[4]=2; tls[1]=8;
    assert(!call(Send,clone));
    assert(fs_call(child,4,args,0,0,0,0,0,&mode,&count));
    assert(!call(Close,clone) && !call(Close,fs)); reset_image();
    request(4,1,0x00646968,0,0);
    assert(!send_msg(sm));
    U32 hid=tls[3];
    request(4,0,1,0,1);
    assert(!send_msg(hid));
    U32 resource=tls[3];
    request(4,0,0,0,0);
    assert(!send_msg(resource) && tls[2]==2);
    U32 memory=tls[3];
    request(4,103,1,0,1);
    assert(!send_msg(hid));
    U32 *data=calloc(1,0x40000); assert(data); io.hid=(U64)data;
    pad_sample(9,100,-100,0,0,1);
    U64 *ring=(U64 *)((Byte *)data+0x9a28);
    assert(data[0x9a00/4]==1 && ring[3]==1 && ring[12]==9);
    io.hid=0; free(data);
    assert(!call(Close,memory) && !call(Close,resource) && !call(Close,hid));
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
    module.state.io=(U64)service_io;
    check_am(sm);
    check_io(sm);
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
    puts("libnx SM: port, CMIF, session isolation, appletOE startup, APM, time:u, FS, HID, focus, invalid requests and exhaustion passed");
}
