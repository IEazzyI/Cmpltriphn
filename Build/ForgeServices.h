// Descriptor decoding for application services. Keep this separate from the
// filesystem domain parser. Zero pointer-buffer size selects alias buffers.
static U32 event_type(State *,U32);
static ForgeBuffer transfers[Slots];
static U32 service_name(const U32 name[2]) {
    // Local strings include a terminator. SM compares exactly eight wire bytes.
    static const struct { char name[9]; U32 type; } table[]={
        {"vi:u",ViRoot},{"nvdrv",NvDriver},{"audren:u",RenderManager},
        {"set",SysLanguage},{"acc:u0",LocalAccount},{"csrng",RandomService}
    };
    for (unsigned i=0;i<sizeof(table)/sizeof(*table);i++)
        if (!memcmp(name,table[i].name,8)) return table[i].type;
    return 0;
}
static ForgeBuffer alias_buffer(volatile U32 *t) {
    U32 flags=t[2];
    return (ForgeBuffer){ t[1]|((U64)(flags>>28)<<32)|((U64)((flags>>2)&0x3fffff)<<36),
                          t[0]|((U64)((flags>>24)&15)<<32) };
}
static U32 app_request(State *s,U32 type,volatile U32 *t) {
    U32 header=t[0],kind=header&65535,flags=t[1],words=flags&1023;
    if (kind==2 && !flags) return 0;
    if (kind<4 || kind>7 || (header>>28)) return FORGE_KERNEL(33);
    U32 special=flags>>31?t[2]:0, pid=special&1,copies=(special>>1)&15;
    U32 x=(header>>16)&15,a=(header>>20)&15,b=(header>>24)&15;
    if (special>>5 || copies>2 || a>1 || b>2 || x>1) return FORGE_KERNEL(115);
    U32 handles=2+(flags>>31)+2*pid, start=handles+copies+2*x;
    ForgeBuffer input={0},output={0};
    if (a) {input=alias_buffer(t+start);start+=3;}
    if (b) {output=alias_buffer(t+start);start+=3*b;}
    if (words<8 || words>64-start) return FORGE_KERNEL(115);
    U32 off=(start+3)&~3u,bytes=(words-8)*4;
    if (t[off]!=0x49434653) return FORGE_KERNEL(115);
    U32 receive=(flags>>10)&15;
    if (!output.size && receive==3 && start+words<=62) {
        volatile U32 *c=t+start+words;
        output=(ForgeBuffer){c[0]|((U64)(c[1]&65535)<<32),c[1]>>16};
    }
    U32 cmd=t[off+2],rc=FORGE_KERNEL(33),child=0,copy=0,extra=0;
    volatile U32 *in=t+off+4;
    U32 data[4]={0};
    if (kind==5 || kind==7) {
        if (cmd==3) rc=0;
        if ((cmd==2 || cmd==4) && type==NvDriver) child=NvDriver;
    } else if (type==ViRoot && cmd==0) child=ViDisplay;
    else if (type==ViDisplay) {
        if (cmd==100) child=ViBinder;
        if (cmd==1010 && bytes>=8 && in[0]==0x61666544 && in[1]==0x00746c75) {
            data[0]=video.display=1; extra=8;rc=0;
        } else if (cmd==1020 && bytes>=8 && in[0]==video.display) {
            video.display=0;rc=0;
        } else if (cmd==1102 && video.display) {
            data[0]=1280;data[2]=720;extra=16;rc=0;
        } else if (cmd==5202 && video.display) {
            copy=make_reader(s,&video.vsync);rc=copy?0:FORGE_KERNEL(105);
        } else if (cmd==2020 && pid && video.display && bytes>=16 && in[bytes/4-4]==1) {
            U32 parcel[7]={12,16,0,28,0,0,1};
            if (output.size>=sizeof(parcel) && copy_out(output.address,parcel,sizeof(parcel))) {
                video.layer=1;data[0]=sizeof(parcel);extra=8;rc=0;
            } else rc=FORGE_KERNEL(115);
        } else if (cmd==2101 && bytes>=16 && video.layer && in[2]==video.layer) {
            video.scaling=in[0];rc=0;
        } else if (cmd==2021 && video.layer) {
            video.layer=0;video.connected=0;memset(video.slots,0,sizeof(video.slots));rc=0;
        }
    } else if (type==ViBinder && bytes>=8 && in[0]==1) {
        if (cmd==1 && bytes>=12 && in[2]<2) {
            int delta=(int)in[1];
            int *refs=&video.refs[in[2]];
            if ((delta==1 && *refs<65535) || (delta==-1 && *refs>0)) { *refs+=delta;rc=0; }
        } else if (cmd==2 && in[1]==15) {
            copy=make_reader(s,&video.available);rc=copy?0:FORGE_KERNEL(105);
        } else if ((cmd==0 || cmd==3) && video.layer) rc=binder_parcel(in[1],input,output);
    } else if (type==NvDriver) {
        if (cmd==3 && copies==2 && bytes>=4 && t[handles]==0xffff8001 &&
            event_type(s,t[handles+1])==TransferObject && transfers[t[handles+1]&31].size>=in[0]) {
            rc=0;
        } else if (cmd==8 && pid && bytes>=8 && in[0]==1) rc=0;
        else if (cmd==0 && input.size && input.size<64) {
            char path[64]={0};
            if (!copy_in(path,input.address,input.size)) return FORGE_KERNEL(115);
            if (!strcmp(path,"/dev/nvmap")) data[0]=1;
            else if (!strcmp(path,"/dev/nvhost-ctrl")) data[0]=2;
            else {data[0]=~0u;data[1]=6;}
            extra=8;rc=0;
        } else if (cmd==2 && bytes>=4 && (in[0]==1 || in[0]==2)) rc=0;
        else if (cmd==1 && bytes>=8 && in[0]==1) {
            U32 payload[8]={0};
            if (!input.size || input.size>sizeof(payload) || output.size<input.size ||
                !copy_in(payload,input.address,input.size)) return FORGE_KERNEL(115);
            rc=nvmap_cmd(in[1],payload,(U32)input.size);
            if (!rc && !copy_out(output.address,payload,(U32)input.size)) return FORGE_KERNEL(115);
        }
    } else if (type==RenderManager && renderer_config(in,bytes)) {
        U64 need=(4096ull+in[4]*1024ull+4095)&~4095ull;
        if (cmd==1) {data[0]=(U32)need;extra=8;rc=0;}
        else if (!cmd && pid && copies==2 && bytes>=72 && t[handles+1]==0xffff8001 &&
                 event_type(s,t[handles])==TransferObject && transfers[t[handles]&31].size>=need &&
                 !renderer.voices) {
            child=RenderStream;
        }
    } else if (type==RenderStream) {
        if (cmd==3) {data[0]=!renderer.started;rc=0;}
        else if (cmd==7) {copy=make_reader(s,&renderer.event);rc=copy?0:FORGE_KERNEL(105);}
        else if (cmd==4 || cmd==10) {
            int16_t pcm[480];
            rc=render_update(input,output,pcm);
#if defined(__APPLE__) && !defined(FORGE_TEST)
            if (!rc && renderer.started && !send_rendered_frame(pcm)) rc=FORGE_KERNEL(105);
#endif
        }
#if defined(__APPLE__) && !defined(FORGE_TEST)
        else if (cmd==5) rc=start_renderer()?0:FORGE_KERNEL(105);
        else if (cmd==6) {stop_renderer();rc=0;}
#endif
    } else if (type==SysLanguage) {
        // Horizon language order. Report the configured locale when recognized.
        static const char languages[][8]={"ja","en-US","fr","de","it","es","zh-CN","ko","nl","pt","ru","zh-TW","en-GB","fr-CA","es-419"};
        const char *lang=getenv("DM_LANG");
        U32 selected=1;
        if (lang && *lang) for (U32 i=0;i<15;i++) if (!strcmp(lang,languages[i])) selected=i;
        if (cmd==0 || (cmd==2 && bytes>=4 && in[0]<15)) {
            memcpy(data,languages[cmd?in[0]:selected],8);extra=8;rc=0;
        } else if (cmd==3 || cmd==6) {data[0]=15;rc=0;}
        else if (cmd==1 || cmd==5) {
            data[0]=output.size>=120?15:output.size/8;
            rc=copy_out(output.address,(void *)languages,data[0]*8)?0:FORGE_KERNEL(115);
        }
    } else if (type==LocalAccount) {
        // Single offline profile. Save directories are isolated per title.
        if (cmd==0) {data[0]=1;rc=0;}
        else if ((cmd==100 || cmd==140) && pid) rc=0;
        else if (cmd==4 || cmd==51) {data[0]=1;extra=16;rc=0;}
        else if (cmd==2) {
            U64 users[16]={1};
            if (output.size>=sizeof(users) && copy_out(output.address,users,sizeof(users))) rc=0;
        }
    } else if (type==RandomService && !cmd && output.size && output.size<=1048576) {
        Byte *buf=malloc(output.size);
        if (buf) {
#if defined(__APPLE__)
            arc4random_buf(buf,output.size);
            rc=copy_out(output.address,buf,output.size)?0:FORGE_KERNEL(115);
#else
            int fd=open("/dev/urandom",O_RDONLY);
            if (fd>=0) {
                if (read(fd,buf,output.size)==(ssize_t)output.size && copy_out(output.address,buf,output.size)) rc=0;
                close(fd);
            }
#endif
            free(buf);
        }
    }
    U32 moved=child?open_session(s,child):0;
    if (child) rc=moved?0:FORGE_KERNEL(105);
    if (moved && child==RenderStream) {
        renderer.voices=in[4]; renderer.sinks=in[5];renderer.rate=in[0];renderer.revision=in[12];
    }
    reply(t,rc,copy?copy:moved,data[0]);
    if (copy) t[2]=2;
    if (extra) {
        t[1]=8+extra/4;
        for (U32 i=1;i<extra/4;i++) t[8+i]=data[i];
        for (U32 i=8+extra/4;i<10+extra/4;i++) t[i]=0;
    }
    return 0;
}
