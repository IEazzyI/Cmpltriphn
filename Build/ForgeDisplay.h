// CPU framebuffer path for libnx native_window. A map ID refers only to an
// allocation registered through nvmap. Never interpret channel/GPU commands.
typedef struct { U64 address,size; } ForgeBuffer;
typedef struct {
    U32 width,height,stride,format,map,offset,log2,held;
    U32 flat[144],length;
} ForgeFrame;
static struct {
    ForgeBuffer maps[64];
    ForgeFrame slots[16];
    U32 connected,display,layer,vsync,available,scaling;
    int refs[2];
} video;

static void signal_reader(U32 handle) {
    U32 i=handle&31;
    if (handle && events[i].reader==handle) {
        events[i].ready=1;
        pthread_cond_broadcast(&changed);
    }
}
static U32 make_reader(State *s,U32 *slot) {
    if (*slot && events[*slot&31].reader==*slot) return 0;
    U32 h=open_session(s,EventReader);
    if (h) {
        events[h&31].reader=h; events[h&31].writer=0; events[h&31].ready=0;
        *slot=h;
    }
    return h;
}
static U32 nvmap_cmd(U32 request,U32 *data,U32 size) {
    U32 cmd=request&65535;
    if (size<8 || ((request>>16)&0x3fff)!=size) return FORGE_KERNEL(115);
    if (cmd==0x101 && size==8 && data[0]) {
        for (U32 i=1;i<64;i++) if (!video.maps[i].size) {
            video.maps[i]=(ForgeBuffer){0,data[0]}; data[1]=i; return 0;
        }
        return FORGE_KERNEL(105);
    }
    U32 id=cmd==0x10e?data[1]:data[0];
    if (!id || id>=64 || !video.maps[id].size) return FORGE_KERNEL(114);
    ForgeBuffer *m=&video.maps[id];
    if (cmd==0x104 && size==32) {
        U64 addr=data[6]|((U64)data[7]<<32);
        if (!addr || addr+m->size<addr || m->address) return FORGE_KERNEL(115);
        m->address=addr; return 0;
    }
    if (cmd==0x10e && size==8) { data[0]=id; return 0; }
    if (cmd==0x105 && size==24) {
        data[2]=data[3]=data[5]=0; data[4]=(U32)m->size;
        for (int i=0;i<16;i++) if (video.slots[i].map==id) video.slots[i]=(ForgeFrame){0};
        *m=(ForgeBuffer){0}; return 0;
    }
    return FORGE_KERNEL(33);
}
static U64 gob_offset(U32 x,U32 y,U32 pitch,U32 log2) {
    U32 rows=8u<<log2;
    return (U64)(y/rows)*pitch*rows+(U64)(x/64)*512*(1u<<log2)
        +((y%rows)/8)*512+((x%64)/32)*256+((y%8)/2)*64+((x%32)/16)*32+(y%2)*16+x%16;
}
static Byte *decode_frame(const ForgeFrame *f) {
    if (!f->map || f->map>=64 || !f->width || !f->height || f->width>4096 ||
        f->height>4096 || f->stride<f->width || f->stride>8192 || f->log2>5 ||
        (f->format!=1 && f->format!=2 && f->format!=4 && f->format!=5)) return NULL;
    ForgeBuffer m=video.maps[f->map];
    U32 bpp=f->format==4?2:4, pitch=(f->stride*bpp+63)&~63u, rows=8u<<f->log2;
    U64 size=(U64)pitch*((f->height+rows-1)&~(rows-1));
    if (!m.address || size>67108864 || f->offset+size>m.size) return NULL;
    Byte *src=malloc(size), *dst=malloc((size_t)f->width*f->height*4);
    if (!src || !dst || !copy_in(src,m.address+f->offset,size)) { free(src);free(dst);return NULL; }
    for (U32 y=0;y<f->height;y++) for (U32 x=0;x<f->width;x+=16/bpp) {
        Byte *p=src+gob_offset(x*bpp,y,pitch,f->log2);
        Byte *d=dst+4*(y*f->width+x);
        U32 n=f->width-x<16/bpp?f->width-x:16/bpp;
        if (f->format==1 || f->format==2) memcpy(d,p,n*4);
        else for (U32 k=0;k<n;k++,p+=bpp,d+=4) {
            if (bpp==2) {
                U32 v=p[0]|(p[1]<<8);
                d[0]=(v>>11)*255/31; d[1]=((v>>5)&63)*255/63; d[2]=(v&31)*255/31;
            } else { d[0]=p[2];d[1]=p[1];d[2]=p[0]; }
            d[3]=255;
        }
    }
    free(src);return dst;
}
#if defined(__APPLE__) && !defined(FORGE_TEST)
extern void ForgePresentPixels(Byte *,U32,U32);
#endif
static U32 queue_buffer(U32 slot) {
    if (slot>=16 || !video.slots[slot].held) return FORGE_KERNEL(114);
    ForgeFrame *f=&video.slots[slot];
    Byte *pixels=decode_frame(f);
    if (!pixels) return FORGE_KERNEL(115);
#if defined(__APPLE__) && !defined(FORGE_TEST)
    ForgePresentPixels(pixels,f->width,f->height);
#else
    free(pixels);
#endif
    f->held=0; signal_reader(video.available); return 0;
}
static U32 parcel_cmd(U32 code,const U32 *a,U32 words,U32 *out,U32 *count) {
    U32 slot=words?a[0]:16;
    *count=1; out[0]=0;
    if (code==10) {
        video.connected=1;
    } else if (code==11) {
        video.connected=0; memset(video.slots,0,sizeof(video.slots)); return 0;
    } else if (!video.connected) return FORGE_KERNEL(114);
    else if (code==14 && slot<16 && words>=2) {
        ForgeFrame *f=&video.slots[slot];
        if (!a[1]) { *f=(ForgeFrame){0}; return 0; }
        if (words<37 || a[2]<132 || a[2]>sizeof(f->flat) || a[2]%4 || a[2]/4>words-4 || a[3])
            return FORGE_KERNEL(115);
        const U32 *b=a+4;
        if (b[13]!=0xdaffcaff || !b[11] || b[11]>=64 || !video.maps[b[11]].address)
            return FORGE_KERNEL(115);
        *f=(ForgeFrame){.width=b[1],.height=b[2],.stride=b[3],.format=b[4],
            .map=b[11],.offset=b[30],.log2=b[32],.length=a[2]};
        memcpy(f->flat,b,a[2]); signal_reader(video.available); return 0;
    } else if (code==3) {
        for (U32 i=0;i<16;i++) if (video.slots[i].map && !video.slots[i].held) {
            video.slots[i].held=1;
            if (video.available) {
                events[video.available&31].ready=0;
                for (U32 j=0;j<16;j++) if (video.slots[j].map && !video.slots[j].held) {
                    signal_reader(video.available);break;
                }
            }
            out[0]=i; out[1]=out[2]=0; *count=3; return 0;
        }
        out[0]=out[1]=0; out[2]=(U32)-11; *count=3; return 0;
    } else if (code==1 && slot<16 && video.slots[slot].held) {
        ForgeFrame *f=&video.slots[slot];
        out[0]=1; out[1]=f->length; out[2]=0; memcpy(out+3,f->flat,f->length);
        *count=4+f->length/4; out[*count-1]=0; return 0;
    } else if (code==8 && slot<16 && video.slots[slot].held) {
        video.slots[slot].held=0; signal_reader(video.available); return 0;
    } else if (code==9 && slot<=2) {
        out[0]=slot==0?1280:slot==1?720:1;out[1]=0;*count=2;return 0;
    } else if (code==7) {
        U32 rc=queue_buffer(slot); if (rc) return rc;
    } else return FORGE_KERNEL(33);
    *count=5;out[0]=1280;out[1]=720;out[2]=out[3]=out[4]=0;return 0;
}
static U32 binder_parcel(U32 code,ForgeBuffer input,ForgeBuffer output) {
    U32 packet[256]={0}, result[160]={0};
    if (input.size<24 || !copy_in(packet,input.address,input.size>sizeof(packet)?sizeof(packet):input.size))
        return FORGE_KERNEL(115);
    U32 offset=packet[1],size=packet[0];
    if (offset<16 || offset>sizeof(packet)-8 || offset%4 || size<8 || size%4 ||
        size>sizeof(packet)-offset || size+offset>input.size) return FORGE_KERNEL(115);
    U32 *p=packet+offset/4;
    if (p[1]>128) return FORGE_KERNEL(115);
    U32 skip=2+(p[1]+2)/2;
    if (skip>size/4) return FORGE_KERNEL(115);
    U32 n=0,rc=parcel_cmd(code,p+skip,size/4-skip,result+4,&n);
    if (rc) return rc;
    result[0]=n*4;result[1]=16;result[3]=16+n*4;
    return output.size>=result[3] && copy_out(output.address,result,result[3])?0:FORGE_KERNEL(115);
}
