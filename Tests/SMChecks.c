#ifdef __APPLE__
#define _DARWIN_C_SOURCE 1
#else
#define _POSIX_C_SOURCE 200809L
#endif
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "../Build/forge_sm.c"
#define FORGE_TEST
#include "../Build/ForgeIO.m"
#define fs_call(...) fs_request(__VA_ARGS__,0,0)

static struct {
    char name[8];
    State state;
} module = { .name = "sm:" };
static U32 tls[64];
static U64 x[22];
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
    assert(call(Send,h)==FORGE_KERNEL(115));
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
    assert(event && tls[2]==2 && call(Send,event)==FORGE_KERNEL(114));
    x[1]=(U64)&event; x[2]=1; x[3]=0;
    assert(call(0x18,0)==FORGE_KERNEL(117));
    focus(1);
    assert(!call(0x18,0));
    assert(am(h,common,1,0,0)==15 && !am(h,common,9,0,0));
    focus(0);
    assert(am(h,common,1,0,0)==15);
    assert(am(h,common,9,0,0)==1);
    am(h,window,10,0,0);
    assert(am(h,self,40,0,0)==1);
    am(h,self,13,3,0x10001);
    am(h,self,16,1,1);
    assert(am(h,funcs,40,0,0)==1);
    assert(!am(h,common,5,0,0) && !am(h,common,6,0,0));
    am(h,self,11,1,1);
    am(h,self,12,1,1);
    prepare_domain(common,1,0,0);
    assert(!call(Send,h) && tls[10]==0x680);
    prepare_domain(common,999,0,0);
    assert(!call(Send,h) && tls[10]==FORGE_KERNEL(33));
    prepare_domain(self,13,3,0);
    tls[1]=8;
    assert(call(Send,h)==FORGE_KERNEL(115));
    prepare_domain(common,0,0,0);
    tls[4]=2;
    tls[1]=8;
    assert(!call(Send,h));
    prepare_domain(common,9,0,0);
    assert(call(Send,h)==FORGE_KERNEL(114));
    assert(!call(Close,h) && !call(Close,event));
}
static U32 path_cmd(U32 volume,U32 cmd,const char *path,U32 mode,U32 *result) {
    U32 args[4]={mode,0,0,0};
    U64 out=0;
    return fs_call(volume,cmd,args,cmd?4:16,0,(U64)path,strlen(path)+1,1,result,&out);
}
static void check_saves(void) {
    U32 attr[18]={1},root=0,file=0,unused=0;
    U64 out=0;
    assert(!fs_call(1,51,attr,72,0,0,0,0,&root,&out));
    assert(path_cmd(root,2,"/../outside",0,&unused));
    assert(path_cmd(root,2,"/dir",0,&unused)==0);
    assert(!path_cmd(root,0,"/dir/new",0,&unused));
    assert(path_cmd(root,0,"/dir/new",0,&unused)==FORGE_EXISTS);
    assert(!path_cmd(root,8,"/dir/new",7,&file));
    U32 args[6]={1,0,0,0,5,0};
    assert(fs_call(file,1,args,24,0,(U64)"state",4,3,&unused,&out));
    assert(!fs_call(file,1,args,24,0,(U64)"state",5,3,&unused,&out));
    assert(!fs_call(file,2,NULL,0,0,0,0,0,&unused,&out));
    assert(!fs_call(root,10,NULL,0,0,0,0,0,&unused,&out));
    forget(file);
    assert(!fs_request(root,5,NULL,0,0,(U64)"/dir/new",9,1,&unused,&out,(U64)"/dir/slot",10));
    assert(!fs_call(root,10,NULL,0,0,0,0,0,&unused,&out));
    forget(root);
    attr[4]=7;
    assert(!fs_call(1,51,attr,72,0,0,0,0,&root,&out));
    assert(path_cmd(root,7,"/dir/slot",0,&unused)==FORGE_MISSING);
    forget(root);
    attr[4]=0;
    assert(!fs_call(1,51,attr,72,0,0,0,0,&root,&out));
    assert(!path_cmd(root,8,"/dir/slot",3,&file));
    char buf[6]={0};
    assert(!fs_call(file,0,args,24,0,(U64)buf,5,2,&unused,&out));
    assert(out==5 && !strcmp(buf,"state"));
    U32 size[2]={2,0};
    assert(!fs_call(file,3,size,8,0,0,0,0,&unused,&out));
    assert(!fs_call(file,4,NULL,0,0,0,0,0,&unused,&out) && out==2);
    forget(file);
    int d=opened[root].plusOne-1;
    assert(!symlinkat("..",d,"escape"));
    assert(fs_call(root,10,NULL,0,0,0,0,0,&unused,&out));
    assert(path_cmd(root,0,"/escape/test",0,&unused));
    assert(!unlinkat(d,"escape",0));
    assert(!path_cmd(root,4,"/dir",0,&unused));
    assert(path_cmd(root,7,"/dir",0,&unused)==FORGE_MISSING);
    forget(root); // discard the failed commit and subsequent deletion
    assert(!fs_call(1,51,attr,72,0,0,0,0,&root,&out));
    assert(!path_cmd(root,8,"/dir/slot",1,&file));
    assert(!fs_call(file,4,NULL,0,0,0,0,0,&unused,&out) && out==5);
    forget(root);
}
static int host_ready;
static HostWaitResult host_wait(U64 unused,const U32 *handles,U64 count,long long timeout) {
    (void)unused;
    assert(count && handles[0]==77 && timeout>=0 && timeout<=2000000);
    if (host_ready && count==2 && handles[1]==99) return (HostWaitResult){0,1};
    return (HostWaitResult){FORGE_KERNEL(117),0};
}
static void check_events(void) {
    U32 reader[2],writer[2];
    for (int i=0;i<2;i++) {
        assert(!call(0x45,0));
        writer[i]=x[1]; reader[i]=x[2];
    }
    x[1]=(U64)reader; x[2]=2; x[3]=0;
    assert(call(0x18,0)==FORGE_KERNEL(117));
    assert(!call(0x11,writer[1]));
    assert(!call(0x18,0) && x[1]==1);
    assert(!call(0x17,reader[1]));
    assert(call(0x17,reader[1])==FORGE_KERNEL(125));
    assert(!call(0x11,writer[0]));
    assert(!call(0x12,writer[0]));
    x[1]=(U64)reader; x[3]=1000000;
    assert(call(0x18,0)==FORGE_KERNEL(117));
    U64 pcm[5]={0,4096,4096,1024,0};
    assert(valid_pcm(pcm));
    pcm[4]=4095; assert(!valid_pcm(pcm));
    sound.reader=reader[1]; sound.tags[0]=22; sound.frames[0]=256; sound.count=1;
    complete_pcm(0);
    assert(!call(0x18,0) && x[1]==1);
    assert(!call(0x17,reader[1]));
    U64 tag=0,released=0;
    assert(!release_pcm((U64)&tag,8,&released) && tag==22 && released==1 && sound.played==256);
    U32 mixed[]={77,reader[1],99};
    x[21]=(U64)host_wait; x[1]=(U64)mixed; x[2]=3; x[3]=0;
    assert(call(0x18,0)==FORGE_KERNEL(117));
    host_ready=1;
    assert(!call(0x18,0) && x[1]==2);
    assert(!call(0x11,writer[1]));
    x[1]=(U64)mixed;
    assert(!call(0x18,0) && x[1]==1);
    for (int i=0;i<2;i++) {
        assert(!call(Close,reader[i]) && !call(Close,writer[i]));
        assert(call(0x11,writer[i])==FORGE_KERNEL(114));
    }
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
    char sandbox[]="/tmp/forge-saves-XXXXXX";
    assert(mkdtemp(sandbox) && !setenv("FORGE_TEST_ROOT",sandbox,1));
    assert(!setenv("NXFORGE_NRO_TITLE","05F81F444944B000",1));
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
    check_saves();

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
    U32 writable=0;
    assert(!path_cmd(2,8,"/data",3,&writable));
    U32 patch[6]={1,0,0,0,1,0}; U64 written=0;
    assert(!fs_call(writable,1,patch,24,0,(U64)"H",1,3,&mode,&written));
    forget(writable);
    char original[5];
    assert(pread(io.fd,original,5,32)==5 && !memcmp(original,"hello",5));
    assert(!call(Close,clone) && !call(Close,fs)); reset_image();
    io.registered=1;
    assert(!fs_call(1,18,NULL,0,0,0,0,0,&mode,&written));
    assert(!path_cmd(2,8,"/data",1,&writable));
    patch[4]=5;
    assert(!fs_call(writable,0,patch,24,0,(U64)original,5,2,&mode,&written));
    assert(written==5 && !memcmp(original,"Hello",5));
    reset_image();
    assert(!setenv("NXFORGE_NRO_TITLE","0000000000000001",1));
    io.registered=1;
    assert(!fs_call(1,18,NULL,0,0,0,0,0,&mode,&written));
    assert(!path_cmd(2,8,"/data",1,&writable));
    written=0;
    assert(!fs_call(writable,0,patch,24,0,(U64)original,5,2,&mode,&written));
    assert(written==5 && !memcmp(original,"hello",5));
    reset_image();
    unlink(path);
    int cleanup=open(sandbox,O_RDONLY|O_DIRECTORY);
    assert(cleanup>=0 && !clear_tree(cleanup,0)); close(cleanup); assert(!rmdir(sandbox));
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
static U32 get_service(U32 sm,const char *name) {
    request(4,1,0,0,0);
    memcpy(tls+8,name,strlen(name));
    assert(!send_msg(sm) && tls[3]);
    return tls[3];
}
static void check_display(U32 sm) {
    U32 vi=get_service(sm,"vi:u");
    request(4,0,0,0,0);
    assert(!send_msg(vi));
    U32 display=tls[3];
    request(4,1010,0x61666544,0x00746c75,0);
    assert(!send_msg(display) && tls[8]==1);
    request(4,5202,1,0,0);
    assert(!send_msg(display) && tls[2]==2);
    U32 vsync=tls[3];
    signal_reader(vsync);
    assert(!call(0x17,vsync));
    assert(!call(Close,vsync) && !video.vsync);
    U32 pixels[128]={0};
    pixels[4]=0x12345678; // GOB byte 16 maps to row 1, column 0.
    pixels[64]=0x89abcdef;
    U32 payload[8]={512};
    assert(!nvmap_cmd(0xc0080101,payload,8));
    U32 map=payload[1];
    payload[0]=map;
    U64 addr=(U64)pixels;
    memcpy(payload+6,&addr,8);
    assert(!nvmap_cmd(0xc0200104,payload,32));
    U32 args[37]={0,1,132,0},out[160],n;
    U32 *b=args+4;
    b[1]=b[3]=16;b[2]=8;b[4]=1;b[11]=map;b[13]=0xdaffcaff;
    assert(!parcel_cmd(10,args,0,out,&n));
    assert(parcel_cmd(14,args,36,out,&n));
    assert(!parcel_cmd(14,args,37,out,&n));
    assert(!parcel_cmd(3,args,0,out,&n) && !out[0] && !out[2]);
    assert(!parcel_cmd(3,args,0,out,&n) && out[2]==(U32)-11);
    U32 *linear=(void *)decode_frame(video.slots);
    assert(linear && linear[16]==pixels[4] && linear[8]==pixels[64]);
    free(linear);
    assert(!parcel_cmd(7,args,1,out,&n));
    assert(parcel_cmd(7,args,1,out,&n));
    assert(!parcel_cmd(11,args,0,out,&n));
    assert(!nvmap_cmd(0xc0180105,payload,24));
    assert(!call(Close,display) && !call(Close,vi));
}
static void check_render(U32 sm) {
    U32 name[2];
    memcpy(name,"audren:u",8);
    assert(service_name(name)==RenderManager);
    memcpy(name,"audren:x",8);
    assert(!service_name(name));
    memcpy(name,"vi:u\0\0\0x",8);
    assert(!service_name(name));
    U32 manager=get_service(sm,"audren:u");
    U32 config[13]={48000,240,2,0,1,1,[12]=0x31564552};
    request(4,1,0,0,0);tls[1]=21;
    memcpy(tls+8,config,sizeof(config));
    assert(!send_msg(manager) && tls[8]==8192);
    x[1]=0x10000;x[2]=8192;
    assert(!call(0x15,0));
    U32 mem=x[1];
    request(4,0,0,0,1);tls[1]=0x8000001a;tls[2]=5;
    tls[5]=mem;tls[6]=0xffff8001;
    memcpy(tls+12,config,sizeof(config));tls[26]=8192;
    assert(!send_msg(manager) && tls[3]);
    U32 stream=tls[3];
    U32 input[(64+16+608+2352+320+16)/4]={0x31564552,16,128,368,112,0,2352,320,16};
    U32 output[92];
    int16_t samples[240],pcm[480];
    for (int i=0;i<240;i++) samples[i]=i-120;
    input[15]=sizeof(input);input[53]=input[54]=0x3f800000;
    U32 *v=input+80,*final=v+92;
    v[2]=0x02000101;v[3]=48000;v[6]=v[15]=1;v[7]=v[8]=0x3f800000;
    U64 addr=(U64)samples;memcpy(v+24,&addr,8);v[26]=480;v[29]=240;
    final[0]=0x3f800000;final[588]=0x101;
    renderer.started=1;
    ForgeBuffer src={(U64)input,sizeof(input)},dst={(U64)output,sizeof(output)};
    assert(!render_update(src,dst,pcm));
    assert(output[32]==240 && output[34]==1);
    for (int i=0;i<480;i++) assert(pcm[i]==samples[i/2]);
    v[26]=2;assert(render_update(src,dst,pcm) && renderer.cursor[0].played==240);
    src.size--;assert(render_update(src,dst,pcm));
    assert(!call(Close,stream) && !renderer.voices);
    assert(!call(Close,mem) && !call(Close,manager));
    U32 lang=get_service(sm,"set");
    request(4,2,10,0,0);
    assert(!send_msg(lang) && tls[8]==0x7572);
    assert(!call(Close,lang));
    U32 acc=get_service(sm,"acc:u0");
    request(4,4,0,0,0);
    assert(!send_msg(acc) && tls[8]==1 && !tls[11]);
    assert(!call(Close,acc));
}
int main(void) {
    x[1] = 0;
    assert(call(Connect,0) == FORGE_KERNEL(102) && x[1] == 0);
    module.name[0] = 'x';
    x[1] = (U64)module.name;
    assert(call(Connect,0) == FORGE_KERNEL(121));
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
    assert(call(Send,sm) == FORGE_KERNEL(115));
    request(4,0,0,0,1);
    tls[8] = 0;
    assert(call(Send,sm) == FORGE_KERNEL(115));
    module.state.io=(U64)service_io;
    check_display(sm);check_render(sm);
    check_am(sm);
    check_io(sm);
    check_events();
    request(4,4,0,0,1);
    assert(!send_msg(sm));
    request(4,1,0x6d7061,0,0);
    assert(send_msg(sm) != 0);
    assert(!call(Close,sm));
    U32 replacement = connect_sm();
    assert(replacement != sm && call(Send,sm) == FORGE_KERNEL(114));
    x[0] = 0;
    assert(forge_sm(x,tls,&module.state,Send,(U64)&module) && x[0] == FORGE_KERNEL(114));
    x[0] = 23;
    assert(!forge_sm(x,tls,&module.state,Send,(U64)&module) && x[0] == 23);
    assert(!forge_sm(x,tls,&module.state,Close,(U64)&module) && x[0] == 23);
    for (unsigned i=4;i<Slots;i++) assert(connect_sm());
    x[1] = (U64)module.name;
    assert(call(Connect,0) == FORGE_KERNEL(105));
    puts("libnx SM: port, CMIF, session isolation, appletOE startup, APM, time:u, FS, save rollback, mixed wait, PCM completion, VI, nvmap, audren, language, account, HID, focus, invalid requests and exhaustion passed");
}
