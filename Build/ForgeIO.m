// Built into the application, never linked into the freestanding guest.
#include <stdint.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/stat.h>
#include <pthread.h>
#include <time.h>
#include <errno.h>
#if defined(__APPLE__) && !defined(FORGE_TEST)
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#include <mach/mach.h>

#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#endif
#ifndef FORGE_TEST
#include "ForgeSM.h"
#endif

typedef struct { U64 a,b; U32 name; unsigned short len; Byte file,flags; } Node;
_Static_assert(sizeof(Node)==24,"DMROMFS1");
static struct {
    int fd; U64 dataEnd, count, poolSize;
    Node *nodes;
    U32 objects[256]; // node + 1, IDs 1 and 2 reserved
    U32 modes[256], cursors[256];
    U32 registered, mounted, styles, active, focusLost, pending;
    U64 hid, sample;
} io = {.fd=-1,.styles=1};
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;

static void forget(U32 id);
static void reset_image(void) {
    for (U32 id=2;id<256;id++) forget(id);
    if (io.fd>=0) close(io.fd);
    free(io.nodes);
    io.fd=-1; io.nodes=NULL; io.registered=io.mounted=0;
    memset(io.objects,0,sizeof(io.objects));
}

static int mount_image(void) {
    if (io.fd>=0) return 1;
    const char *path=getenv("DM_ROMFS");
    if (!path || !*path) return 0;
    int fd=open(path,O_RDONLY|O_CLOEXEC);
    if (fd<0) return 0;
    U64 h[4]; struct stat st;
    if (fstat(fd,&st) || !S_ISREG(st.st_mode) || pread(fd,h,32,0)!=32 ||
        memcmp(h,"DMROMFS1",8) || h[1]<32 || h[1]>(U64)st.st_size ||
        h[2]>(U64)st.st_size-h[1] || h[2]>128*1024*1024 ||
        !h[3] || h[3]>h[2]/24) { close(fd); return 0; }
    Node *nodes=malloc(h[2]);
    if (!nodes || pread(fd,nodes,h[2],h[1])!=(ssize_t)h[2] || nodes[0].file) {
        free(nodes); close(fd); return 0;
    }
    io.fd=fd; io.dataEnd=h[1]; io.count=h[3]; io.nodes=nodes; io.poolSize=h[2]-24*h[3];
    return 1;
}

// Resolve only against the archive index. Guest paths never reach open().
static int lookup(const char *path) {
    if (!io.nodes || *path!='/') return -1;
    U32 current=0;
    while (*path) {
        while (*path=='/') path++;
        if (!*path) break;
        size_t n=strcspn(path,"/");
        if ((n==1 && *path=='.') || (n==2 && !memcmp(path,"..",2))) return -1;
        Node dir=io.nodes[current];
        if (dir.file || dir.a>io.count || dir.b>io.count-dir.a) return -1;
        U64 i=dir.a;
        for (;i<dir.a+dir.b;i++) {
            Node item=io.nodes[i];
            if (item.len!=n || (U64)item.name+n>io.poolSize) continue;
            if (!memcmp((char *)(io.nodes+io.count)+item.name,path,n)) break;
        }
        if (i==dir.a+dir.b) return -1;
        current=(U32)i; path+=n;
    }
    Node f=io.nodes[current];
    if (f.file && (f.file!=1 || f.a<32 || f.a>io.dataEnd || f.b>io.dataEnd-f.a)) return -1;
    return (int)current;
}

static int copy_in(void *out,U64 addr,size_t len) {
    if (!addr || addr+len<addr) return 0;
#if defined(__APPLE__) && !defined(FORGE_TEST)
    vm_size_t got=0;
    return vm_read_overwrite(mach_task_self(),addr,len,(vm_address_t)out,&got)==0 && got==len;
#else
    memcpy(out,(void *)addr,len); return 1;
#endif
}

static int copy_out(U64 addr,void *src,U32 len) {
    if (!addr || addr+len<addr) return 0;
#if defined(__APPLE__) && !defined(FORGE_TEST)
    return vm_write(mach_task_self(),addr,(vm_offset_t)src,len)==0;
#else
    memcpy((void *)addr,src,len); return 1;
#endif
}

#include "ForgeFS.h"

static U32 fs_request(U32 id,U32 cmd,volatile U32 *in,U32 bytes,U32 pid,
                   U64 addr,U64 len,U32 descriptor,U32 *child,U64 *out,U64 addr2,U64 len2) {
    if (id==1 && cmd==1 && pid && bytes==8) { io.registered=1; return 0; }
    if (!io.registered) return FORGE_KERNEL(114);
    if (id==1 && (cmd==18 || cmd==51)) {
        char name[180]="sdmc";
        U32 obj=2;
        if (cmd==51) {
            if (bytes!=72) return FORGE_KERNEL(115);
            obj=vacant(); if (!obj) return FORGE_KERNEL(105);
            memcpy(name,"save-",5);
            for (U32 i=0;i<18;i++) snprintf(name+5+8*i,9,"%08x",in[i]);
        } else {
            if (!mount_image()) return FORGE_MISSING;
            if (io.mounted) return FORGE_KERNEL(105);
        }
        int fd=cmd==51?begin_save(obj,name):game_root(name);
        if (fd<0 && obj!=2) return FORGE_KERNEL(115);
        if (obj==2) io.mounted=1;
        opened[obj].plusOne=fd+1; io.objects[obj]=FORGE_MOUNT;
        *child=obj; return 0;
    }
    if (id>=256 || id<2 || !io.objects[id]) return FORGE_KERNEL(114);
    if (io.objects[id]==FORGE_MOUNT) {
        if (cmd==10) {
            if (id!=2) return commit_save(id);
            for (U32 i=3;i<256;i++) if (opened[i].volume==id && io.objects[i]==FORGE_LOCAL && (io.modes[i]&2) && fsync(opened[i].plusOne-1))
                return FORGE_KERNEL(115);
            return 0;
        }
        char path[0x302],to[0x302];
        if (descriptor!=1 || !path_text(addr,len,path)) return FORGE_KERNEL(115);
        if ((cmd==5 || cmd==6) && !path_text(addr2,len2,to)) return FORGE_KERNEL(115);
        return volume_path(id,cmd,in,bytes,path,len2?to:NULL,child,out);
    }
    if (io.objects[id]==FORGE_LOCAL || io.objects[id]==FORGE_DIRECTORY)
        return local_call(id,cmd,in,bytes,addr,len,descriptor,out);
    Node file=io.nodes[io.objects[id]-1];
    if (cmd==4) { *out=file.b; return 0; }
    if (cmd!=0 || bytes!=24 || descriptor!=2) return FORGE_KERNEL(33);
    U64 pos=in[2]|((U64)in[3]<<32), size=in[4]|((U64)in[5]<<32);
    if (pos>file.b || size>len || addr+size<addr || (size && !addr)) return FORGE_KERNEL(115);
    if (size>file.b-pos) size=file.b-pos;
    while (*out<size) {
        size_t chunk=size-*out>1048576 ? 1048576 : size-*out;
        ssize_t n=pread(io.fd,(void *)(addr+*out),chunk,file.a+pos+*out);
        if (n<0 && errno==EINTR) continue;
        if (n<=0) return FORGE_KERNEL(115);
        *out+=n;
    }
    return 0;
}

static struct { U32 reader,writer,ready; } events[Slots];
#include "ForgeAudio.h"
#include "ForgeDisplay.h"
#include "ForgeRenderer.h"
#include "ForgeServices.h"

static U32 io_send(State *s,U32 *slot,U32 entry,volatile U32 *t) {
    if (!t) return FORGE_KERNEL(115);
    if ((entry&31)>=ViRoot) return app_request(s,entry&31,t);
    U32 kind=t[0]&65535, flags=t[1], type=entry&31, words=flags&1023;
    if (kind==2 && !flags) return 0;
    if (kind<4 || kind>7 || (flags&0x7ffffc00)) return FORGE_KERNEL(115);
    U32 pid=flags>>31, start=pid?5:2, descriptor=0;
    U32 audioOpen=type==ForgeAudioManager && (t[0]>>16)==0x110;
    if (audioOpen) {
        if (!pid || t[2]!=3 || t[5]!=0xffff8001) return FORGE_KERNEL(115);
        start=9; // special header, PID, process handle, input A, then output B
    } else if (pid && t[2]!=1) return FORGE_KERNEL(115);
    U64 addr=0,len=0,addr2=0,len2=0;
    if ((t[0]>>16)==1 || (t[0]>>16)==2) {
        U32 x=t[start]; descriptor=1;
        addr=t[start+1]|((U64)((x>>12)&15)<<32)|((U64)((x>>6)&63)<<36);
        len=x>>16; start+=2;
        if ((t[0]>>16)==2) {
            x=t[start];
            addr2=t[start+1]|((U64)((x>>12)&15)<<32)|((U64)((x>>6)&63)<<36);
            len2=x>>16; start+=2;
        }
    } else if (audioOpen || (t[0]>>16)==0x100 || (t[0]>>16)==0x10) {
        U32 b=t[start+2]; descriptor=(t[0]>>16)==0x10?3:2;
        addr=t[start+1]|((U64)(b>>28)<<32)|((U64)((b>>2)&0x3fffff)<<36);
        len=t[start]|((U64)((b>>24)&15)<<32); start+=3;
    } else if (t[0]>>16) return FORGE_KERNEL(115);
    if (words<8 || words>64-start) return FORGE_KERNEL(115);
    U32 off=(start+3)&~3u, control=kind==5 || kind==7;
    U32 dom=type==FsDomain && !control, id=0, bytes=(words-8)*4;
    if (dom) {
        U32 header=t[off]; id=t[off+1];
        if (!id || id>=256) return FORGE_KERNEL(114);
        if (header==2 && words==8) {
            if (id>=3 && !io.objects[id]) return FORGE_KERNEL(114);
            if (id==2) io.mounted=0;
            if (id==1) reset_image();
            forget(id); t[0]=t[1]=0; return 0;
        }
        if ((header&65535)!=1 || header>>16<16 || (header>>16)>bytes) return FORGE_KERNEL(115);
        bytes=(header>>16)-16; off+=4;
    }
    if (t[off]!=0x49434653) return FORGE_KERNEL(115);
    U32 cmd=t[off+2], rc=FORGE_KERNEL(33), child=0, handle=0, copy=0;
    U64 value=0;
#if defined(__APPLE__) && !defined(FORGE_TEST)
    if (!control && (type==ForgeAudioManager || type==ForgeAudioStream))
        return audio_cmd(s,type,cmd,t+off+4,bytes,addr,len,descriptor,t);
#endif
    if (control) {
        if (cmd==3) { value=0x400; rc=0; }
        else if (!cmd && type==Fs) {
            if (!CAS(slot,entry,(entry&~31u)|FsDomain)) return FORGE_KERNEL(114);
            value=1; rc=0;
        } else if ((cmd==2 || cmd==4) && type==FsDomain) {
            handle=open_session(s,FsDomain); rc=handle?0:FORGE_KERNEL(105);
        }
    } else if (type==TimeService && cmd<=4) {
        handle=open_session(s,cmd==3?ZoneService:ClockService);
        if (handle && cmd==2) __atomic_fetch_or(&s->slots[handle&(Slots-1)],1u<<16,__ATOMIC_RELEASE);
        rc=handle?0:FORGE_KERNEL(105);
    } else if (type==ClockService && cmd==0) {
        struct timespec now;
        int steady=(entry>>16)&1;
        if (clock_gettime(steady?CLOCK_MONOTONIC:CLOCK_REALTIME,&now)) return FORGE_KERNEL(115);
        U64 seconds=now.tv_sec;
        reply(t,0,0,(U32)seconds);
        t[9]=seconds>>32;
        t[1]=steady?14:10;
        if (steady) {
            t[10]=0x4e584647; t[11]=0x434c4f43; t[12]=0; t[13]=1;
            t[14]=t[15]=0;
        }
        return 0;
    } else if (type==ZoneService && cmd==101 && bytes>=8) {
        time_t seconds=t[off+4]|((U64)t[off+5]<<32);
        struct tm stamp;
        if (!gmtime_r(&seconds,&stamp) || stamp.tm_year<-1900 || stamp.tm_year>63635)
            return FORGE_KERNEL(115);
        reply(t,0,0,(U32)(stamp.tm_year+1900)|((U32)(stamp.tm_mon+1)<<16)|((U32)stamp.tm_mday<<24));
        t[1]=16;
        t[9]=stamp.tm_hour|(stamp.tm_min<<8)|(stamp.tm_sec<<16);
        t[10]=stamp.tm_wday; t[11]=stamp.tm_yday;
        t[12]=0x435455; // UTC
        t[13]=t[14]=t[15]=t[16]=t[17]=0;
        return 0;
    } else if (dom) {
        rc=fs_request(id,cmd,t+off+4,bytes,pid,addr,len,descriptor,&child,&value,addr2,len2);
    } else if (type==Hid && cmd==0 && pid && bytes>=8) {
        handle=open_session(s,HidResource); rc=handle?0:FORGE_KERNEL(105);
    } else if (type==HidResource && cmd==0) {
        handle=open_session(s,HidMemory); copy=1; rc=handle?0:FORGE_KERNEL(105);
    } else if (type==Hid && pid) {
        if (cmd==100 && bytes>=16) { io.styles=t[off+4]; rc=0; }
        if (cmd==101) { value=io.styles; rc=0; }
        if (cmd==102 && descriptor==1 && len && len<=40 && !(len%4)) {
            U32 ids[10];
            if (!copy_in(ids,addr,len)) return FORGE_KERNEL(115);
            for (U32 i=0;i<len/4;i++) if (!ids[i]) rc=0;
        }
        if (cmd==103 || cmd==109 || cmd==104) { io.active=cmd!=104; rc=0; }
    }
    if (!dom) {
        reply(t,rc,handle,(U32)value);
        if (handle && copy) t[2]=2;
    } else {
        t[0]=0; t[1]=14; t[2]=t[3]=0; t[4]=child!=0;
        t[5]=t[6]=t[7]=0; t[8]=0x4f434653; t[9]=0; t[10]=rc; t[11]=0;
        t[12]=child?child:(U32)value; t[13]=value>>32; t[14]=t[15]=0;
    }
    return 0;
}

static U32 event_type(State *s,U32 h) {
    if ((h&0xffff0000u)!=TAG) return 0;
    U32 slot=LOAD(&s->slots[h&(Slots-1)]);
    return ((slot^h)&0xffe0)?0:slot&31;
}

static void focus(U32 lost) {
    pthread_mutex_lock(&mutex);
    if (lost!=io.focusLost) {
        io.focusLost=lost;
        io.pending=1;
        pthread_cond_broadcast(&changed);
    }
    pthread_mutex_unlock(&mutex);
}



static U32 create_pair(State *s,U64 *r) {
    U32 w=open_session(s,EventWriter);
    if (!w) return FORGE_KERNEL(105);
    U32 h=open_session(s,EventReader);
    if (!h) {
        __atomic_store_n(&s->slots[w&31],w&0xffe0,__ATOMIC_RELEASE);
        return FORGE_KERNEL(105);
    }
    events[h&31].reader=h;
    events[h&31].writer=w;
    events[h&31].ready=0;
    r[1]=w; r[2]=h;
    return 0;
}

// AAPCS64 returns this two-word result in x0/x1, the same registers used
// by svcWaitSynchronization. Never pass a virtual handle to the host gate.
typedef struct { U64 result,index; } HostWaitResult;
typedef HostWaitResult (*HostWait)(U64,const U32 *,U64,long long);

static U64 monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC,&ts);
    return (U64)ts.tv_sec*1000000000+ts.tv_nsec;
}

static U32 wait_mixed(State *s,const U32 *handles,U32 count,long long timeout,U64 *index,HostWait host) {
    if (!host) return FORGE_KERNEL(33);
    U32 native[64],original[64],n=0;
    for (U32 i=0;i<count;i++) if ((handles[i]&0xffff0000u)!=TAG) {
        native[n]=handles[i]; original[n++]=i;
    }
    U64 start=monotonic_ns();
    for (;;) {
        U32 ready=count;
        for (U32 i=0;i<count;i++) {
            U32 h=handles[i];
            if ((h&0xffff0000u)!=TAG) continue;
            U32 type=event_type(s,h);
            if (type!=MessageEvent && type!=EventReader) return FORGE_KERNEL(114);
            if (ready==count && (type==MessageEvent?io.pending:events[h&31].ready)) ready=i;
        }
        if (ready<original[0]) { *index=ready; return 0; }
        U64 elapsed=monotonic_ns()-start;
        // Short bounded host waits let concurrent guest signals make progress.
        U64 slice=2000000;
        if (timeout>=0) {
            U64 left=elapsed>=(U64)timeout?0:(U64)timeout-elapsed;
            if (left<slice) slice=left;
        }
        U32 limit=n;
        if (ready<count) {
            slice=0;
            while (limit && original[limit-1]>ready) limit--;
        }
        pthread_mutex_unlock(&mutex);
        HostWaitResult result=host(0,native,limit,(long long)slice);
        pthread_mutex_lock(&mutex);
        if (!result.result) {
            if (result.index>=limit) return FORGE_KERNEL(114);
            *index=original[result.index]; return 0;
        }
        if (result.result!=FORGE_KERNEL(117)) return (U32)result.result;
        if (ready<count) { *index=ready; return 0; }
        if (!slice) return FORGE_KERNEL(117);
    }
}

static U32 wait_events(State *s,U32 *handles,U32 count,long long timeout,U64 *index) {
    struct timespec end;
    clock_gettime(CLOCK_REALTIME,&end);
    if (timeout>0) {
        end.tv_sec+=timeout/1000000000;
        end.tv_nsec+=timeout%1000000000;
        if (end.tv_nsec>=1000000000) { end.tv_nsec-=1000000000; end.tv_sec++; }
    }
    for (;;) {
        for (U32 i=0;i<count;i++) {
            U32 h=handles[i], type=event_type(s,h);
            if (type!=MessageEvent && type!=EventReader) return FORGE_KERNEL(114);
            if (type==MessageEvent?io.pending:events[h&31].ready) {
                *index=i; return 0;
            }
        }
        if (!timeout) return FORGE_KERNEL(117);
        int err=timeout<0 ? pthread_cond_wait(&changed,&mutex) :
                            pthread_cond_timedwait(&changed,&mutex,&end);
        if (err==ETIMEDOUT) return FORGE_KERNEL(117);
        if (err) return FORGE_KERNEL(118);
    }
}

// libnx FullKey, player 1. Publish the tail only after completing the sample.
static void pad_sample(U64 buttons,int lx,int ly,int rx,int ry,int connected) {
    if (!io.hid) return;
    Byte *pad=(Byte *)io.hid+0x9a00;
    U64 *ring=(U64 *)(pad+0x28);
    U64 n=++io.sample, index=n%17;
    U64 *row=ring+4+6*index;
    row[1]=n; row[2]=buttons;
    row[3]=(U32)lx|((U64)(U32)ly<<32);
    row[4]=(U32)rx|((U64)(U32)ry<<32);
    row[5]=connected?1:0;
    __atomic_store_n(row,n,__ATOMIC_RELEASE);
    ring[1]=17;
    __atomic_store_n(ring+2,index,__ATOMIC_RELEASE);
    __atomic_store_n(ring+3,n<17?n:17,__ATOMIC_RELEASE);
    __atomic_store_n((U32 *)pad,(connected && io.active && (io.styles&1))?1u:0u,__ATOMIC_RELEASE);
}

#if defined(__APPLE__) && !defined(FORGE_TEST)
extern BOOL ForgeReadTouchPad(uint64_t *buttons,int *axes);
static void poll_pad(void) {
    GCExtendedGamepad *p=GCController.controllers.firstObject.extendedGamepad;
    uint64_t bits=0;
    if (p) {
        GCControllerButtonInput *keys[]={p.buttonB,p.buttonA,p.buttonY,p.buttonX,
            p.leftThumbstickButton,p.rightThumbstickButton,p.leftShoulder,p.rightShoulder,
            p.leftTrigger,p.rightTrigger,p.buttonMenu,p.buttonOptions,
            p.dpad.left,p.dpad.up,p.dpad.right,p.dpad.down};
        for (unsigned i=0;i<16;i++) if (keys[i].isPressed) bits|=1ull<<i;
    }
    int axes[4]={(int)(p.leftThumbstick.xAxis.value*32767),(int)(p.leftThumbstick.yAxis.value*32767),
                 (int)(p.rightThumbstick.xAxis.value*32767),(int)(p.rightThumbstick.yAxis.value*32767)};
    BOOL overlay=ForgeReadTouchPad(&bits,axes);
    if (pthread_mutex_trylock(&mutex)) return;
    signal_reader(video.vsync);
    if (io.focusLost) pad_sample(0,0,0,0,0,overlay || p!=nil);
    else pad_sample(bits,axes[0],axes[1],axes[2],axes[3],overlay || p!=nil);
    pthread_mutex_unlock(&mutex);
}
#endif

static U32 service_io(State *s,U64 *r,volatile U32 *t,U32 svc) {
    U32 h=(U32)r[0], handles[64], count=0;
    if (svc==0x15) {
        if (!r[1] || !r[2] || ((r[1]|r[2])&4095) || r[1]+r[2]<r[1]) {
            r[0]=FORGE_KERNEL(115);return 1;
        }
        pthread_mutex_lock(&mutex);
        U32 obj=open_session(s,TransferObject);
        if (obj) transfers[obj&31]=(ForgeBuffer){r[1],r[2]};
        pthread_mutex_unlock(&mutex);
        r[0]=obj?0:FORGE_KERNEL(105);r[1]=obj;return 1;
    }
    if (svc==0x45) {
        pthread_mutex_lock(&mutex);
        r[0]=create_pair(s,r);
        pthread_mutex_unlock(&mutex);
        return 1;
    }
    if (svc==0x18) {
        if (!r[2] || r[2]>64 || !copy_in(handles,r[1],r[2]*sizeof(U32))) return 0;
        count=r[2];
        U32 tagged=0;
        for (U32 i=0;i<count;i++) if ((handles[i]&0xffff0000u)==TAG) tagged++;
        if (!tagged) return 0;
        if (tagged!=count) {
            pthread_mutex_lock(&mutex);
            r[0]=wait_mixed(s,handles,count,(long long)r[3],&r[1],(HostWait)(uintptr_t)r[21]);
            pthread_mutex_unlock(&mutex);
            return 1;
        }
        h=handles[0];
    }
    U32 type=event_type(s,h);
    if (!type) {
        if ((h&0xffff0000u)!=TAG) return 0;
        r[0]=FORGE_KERNEL(114); return 1;
    }
    U32 rc=FORGE_KERNEL(114);
    pthread_mutex_lock(&mutex);
    if (event_type(s,h)!=type) goto done;
    if (svc==Send && type==Client && t && t[0]==4 && t[1]==10 &&
        t[4]==0x49434653 && t[6]==1) {
        U32 name[2]={t[8],t[9]};
        U32 *slot=&s->slots[h&31];
        U32 target=service_name(name);
        if (target) {
            U32 m=open_session(s,target);
            reply(t,m?0:FORGE_KERNEL(105),m,0);rc=0;
        } else rc=dispatch(s,slot,LOAD(slot),t);
        static U32 budget=64;
        if (budget) {
            budget--;
            char label[9]={0};
            memcpy(label,name,8);
            for (int i=0;i<8;i++) if (label[i] && (label[i]<32 || label[i]>126)) label[i]='?';
            fprintf(stderr,"[NXForgeGG] NRO sm %.8s result=0x%x\n",label,rc?rc:t[6]);
        }
    } else if (svc==0x18) {
        rc=wait_events(s,handles,count,(long long)r[3],&r[1]);
    } else if (svc==0x17 && type==MessageEvent) {
        rc=io.pending?0:FORGE_KERNEL(125);
    } else if (svc==Close && (type==MessageEvent || type==EventReader || type==EventWriter)) {
        U32 *slot=&s->slots[h&31], old=LOAD(slot);
        if (CAS(slot,old,old&0xffe0)) {
            rc=0;
            if (type==EventReader) {
                events[h&31].reader=0;
                if (video.available==h) video.available=0;
                if (video.vsync==h) video.vsync=0;
                if (renderer.event==h) renderer.event=0;
            }
            if (sound.reader==h) sound.reader=0;
            if (type==EventWriter) for (U32 i=0;i<Slots;i++)
                if (events[i].writer==h) events[i].writer=0;
        }
        pthread_cond_broadcast(&changed);
    } else if ((svc==0x11 || svc==0x12) && type==EventWriter) {
        for (U32 i=0;i<Slots;i++) if (events[i].writer==h && events[i].reader) {
            events[i].ready=svc==0x11; rc=0;
            if (events[i].ready) pthread_cond_broadcast(&changed);
            break;
        }
    } else if ((svc==0x12 || svc==0x17) && type==EventReader) {
        rc=(svc==0x17 && !events[h&31].ready)?FORGE_KERNEL(125):0;
        events[h&31].ready=0;
    } else if (type==EventReader || type==EventWriter) {
        rc=FORGE_KERNEL(114);
    } else if (svc==Send && type==Domain && t && (t[0]==4 || t[0]==6) &&
               t[1]>=12 && t[1]<=62 && t[4]==0x100001 && t[5]==Common &&
               t[8]==0x49434653 && (t[10]==1 || t[10]==9)) {
        U32 cmd=t[10], *slot=&s->slots[h&(Slots-1)];
        rc=dispatch(s,slot,LOAD(slot),t);
        if (!rc && cmd==9) t[12]=!io.focusLost;
        if (!rc && cmd==1 && io.pending) {
            io.pending=0; t[10]=0; t[12]=15; // FocusStateChanged
        }
#if defined(__APPLE__) && !defined(FORGE_TEST)
    } else if (svc==Close && type==ForgeAudioStream) {
        close_pcm();
        pthread_mutex_unlock(&mutex);
        return 0;
#endif
    } else if (svc==Close && type==RenderStream) {
#if defined(__APPLE__) && !defined(FORGE_TEST)
        stop_renderer();
#endif
        memset(&renderer,0,sizeof(renderer));
        pthread_mutex_unlock(&mutex);
        return 0;
    } else if (svc==Send && type>=Fs && type!=HidMemory) {
        U32 *slot=&s->slots[h&(Slots-1)];
        rc=io_send(s,slot,LOAD(slot),t);
#if defined(__APPLE__) && !defined(FORGE_TEST)
    } else if (type==HidMemory && (svc==0x13 || svc==0x14)) {
        if (r[2]!=0x40000 || r[1]<0x4000 || r[1]+0x44000<r[1] || (r[1]&0xfff)) { rc=FORGE_KERNEL(115); goto done; }
        vm_address_t address=r[1]&~0x3fffull;
        vm_size_t extent=address==r[1]?0x40000:0x44000;
        if (svc==0x13 && !io.hid && r[3]==1) {
            // Fixed, without OVERWRITE: never replace an existing mapping.
            if (vm_allocate(mach_task_self(),&address,extent,VM_FLAGS_FIXED)==0) {
                io.hid=r[1]; io.sample=0; rc=0;
            } else rc=FORGE_KERNEL(106);
        } else if (svc==0x14 && io.hid==r[1]) {
            if (!vm_deallocate(mach_task_self(),address,extent)) {
                io.hid=0; rc=0;
            }
        }
#endif
    } else {
        pthread_mutex_unlock(&mutex);
        return 0;
    }
done:
    pthread_mutex_unlock(&mutex);
    r[0]=rc;
    return 1;
}

#if defined(__APPLE__) && !defined(FORGE_TEST)
// dyld supplies the actual relocated sections. Only touch the reserved
// aligned word in our own writable module, before the guest's CRT starts.
static void attach_image(const struct mach_header *header,intptr_t slide) {
    (void)slide;
    if (header->magic!=MH_MAGIC_64 || header->filetype!=MH_DYLIB) return;
    const struct mach_header_64 *mh=(const struct mach_header_64 *)header;
    unsigned long nx=0,nw=0;
    Byte *x=getsectiondata(mh,"__TEXT","__dmmainx0",&nx);
    if (!x || nx<128 || memcmp(x+0x58,"FGIO",4) || memcmp(x+96,"MOD0",4)) return;
    Byte *w=getsectiondata(mh,"__DMmainW","__img",&nw);
    U32 at; memcpy(&at,x+0x5c,4);
    if (!w || nw<8 || at>nw-8 || (at&7)) return;
    U64 hook=(U64)(uintptr_t)&service_io;
    memcpy(w+at,&hook,sizeof(hook));
    fprintf(stderr,"[NXForgeGG] NRO service adapter attached\n");
    dispatch_async(dispatch_get_main_queue(), ^{
        static dispatch_once_t once;
        dispatch_once(&once,^{
            NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
            [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
                        usingBlock:^(NSNotification *note){ (void)note; focus(1); }];
            [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil
                        usingBlock:^(NSNotification *note){ (void)note; focus(0); }];
            [NSTimer scheduledTimerWithTimeInterval:1.0/60 repeats:YES block:^(NSTimer *timer){
                (void)timer; poll_pad();
            }];
        });
    });
}
__attribute__((constructor)) static void install_io(void) {
    _dyld_register_func_for_add_image(attach_image);
}
#endif
