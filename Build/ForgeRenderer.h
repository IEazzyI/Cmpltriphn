// REV1..REV4 direct final mix. Voice position is kept per renderer voice,
// and advanced only after a successful update.
#include <math.h>
typedef struct { U64 played; U32 consumed; double position; } VoiceCursor;
static struct {
    U32 voices,sinks,rate,revision,event,started;
    VoiceCursor cursor[256];
} renderer;
static float sample_float(U32 word) {
    float v; memcpy(&v,&word,4); return isfinite(v)?v:0;
}
static int renderer_config(volatile U32 *in,U32 bytes) {
    return bytes>=52 && (in[0]==48000 || in[0]==32000) && in[1]==in[0]/200 &&
        in[2] && in[2]<=24 && !in[3] && in[4] && in[4]<=256 && in[5] && in[5]<=16 &&
        !in[6] && !in[9] && (in[12]&0xffffff)==0x564552 && in[12]>=0x31564552 && in[12]<=0x34564552;
}
static int mix_voice(const U32 *v,const U32 *channels,U32 count,VoiceCursor *cur,float *mix) {
    if (!(v[2]&0xff00)) return 1;
    if (v[2]&255) *cur=(VoiceCursor){0};
    U32 state=(v[2]>>16)&255, fmt=v[2]>>24, nc=v[6], head=v[16]&65535;
    if (state==1 || state==2 || !v[15]) return 1;
    if (state || (fmt!=2 && fmt!=5) || !nc || nc>2 || v[15]>4 || head>=4 ||
        v[22] || !v[3] || v[3]>192000 || (v[9]&255) || (v[12]&255)) return 0;
    double step=(double)sample_float(v[7])*v[3]/48000;
    if (!(step>0 && step<=16)) return 0;
    float gain[2][2]={{0}};
    for (U32 k=0;k<nc;k++) {
        U32 channel=v[80+k]; if (channel>=count) return 0;
        for (U32 o=0;o<2;o++) gain[k][o]=sample_float(v[8])*sample_float(channels[channel*28+1+o]);
    }
    U32 stride=nc*(fmt==2?2:4),frame=0;
    for (U32 j=0;j<v[15] && frame<240;j++) {
        const U32 *w=v+24+14*((head+j)%4);
        U64 addr=w[0]|((U64)w[1]<<32), size=w[2]|((U64)w[3]<<32);
        U32 first=w[4],end=w[5];
        if (!addr || addr+size<addr || first>=end || (U64)end*stride>size) return 0;
        U32 length=end-first;
        Byte scratch[4096];
        while (frame<240) {
            if (cur->position>=length) {
                cur->position-=length;
                if (!(w[6]&255)) {cur->consumed++;break;}
                continue;
            }
            U32 base=(U32)cur->position, span=length-base;
            if (span>sizeof(scratch)/stride) span=sizeof(scratch)/stride;
            if (!copy_in(scratch,addr+(U64)(first+base)*stride,span*stride)) return 0;
            while (frame<240 && cur->position<base+span) {
                const Byte *p=scratch+((U32)cur->position-base)*stride;
                for (U32 k=0;k<nc;k++) {
                    float x;
                    if (fmt==2) { int16_t q; memcpy(&q,p+2*k,2); x=q; }
                    else { U32 q; memcpy(&q,p+4*k,4); x=sample_float(q)*32767; }
                    mix[2*frame]+=gain[k][0]*x; mix[2*frame+1]+=gain[k][1]*x;
                }
                U32 old=(U32)cur->position;
                cur->position+=step;
                cur->played+=(U32)cur->position-old;
                frame++;
            }
        }
        if (frame==240 && cur->position>=length && !(w[6]&255)) {
            cur->position-=length; cur->consumed++;
        }
    }
    return 1;
}
static U32 render_update(ForgeBuffer input,ForgeBuffer output,int16_t pcm[480]) {
    U32 count=renderer.voices, sinks=renderer.sinks;
    U32 inSize=64+16+count*(128+112+368)+2352+sinks*320+16;
    U32 outSize=64+count*(64+16)+sinks*32+16+176;
    if (!count || input.size<inSize || output.size<outSize) return FORGE_KERNEL(115);
    U32 *in=malloc(inSize),*out=calloc(1,outSize);
    VoiceCursor *next=malloc(count*sizeof(*next));
    U32 rc=FORGE_KERNEL(115);
    if (!in || !out || !next || !copy_in(in,input.address,inSize)) goto finish;
    if (in[0]!=renderer.revision || in[1]!=16 || in[2]!=128*count || in[3]!=368*count ||
        in[4]!=112*count || in[5] || in[6]!=2352 || in[7]!=320*sinks || in[8]!=16 ||
        in[15]<inSize || in[15]>input.size) goto finish;
    out[0]=in[0];out[1]=176;out[2]=64*count;out[3]=16*count;
    out[7]=32*sinks;out[8]=16;out[15]=outSize;
    for (U32 i=0;i<4*count;i++) {
        U32 state=in[20+i*8+4];
        out[16+i*4]=state==4?5:state==2?3:0;
    }
    const U32 *channels=in+20+32*count,*voices=channels+28*count,*final=voices+92*count;
    const U32 *sink=final+588;
    float mix[480]={0};
    memcpy(next,renderer.cursor,count*sizeof(*next));
    for (U32 i=0;i<count;i++) {
        U32 *status=out+16+count*16+i*4;
        if (renderer.started && !mix_voice(voices+i*92,channels,count,next+i,mix)) {
            rc=FORGE_KERNEL(33);goto finish;
        }
        status[0]=(U32)next[i].played;status[1]=next[i].played>>32;status[2]=next[i].consumed;
    }
    float volume=sample_float(final[0]);
    int device=0;
    for (U32 i=0;i<sinks;i++) {
        U32 kind=sink[i*80];
        if (!(kind&0xff00)) continue;
        if ((kind&255)!=1) {rc=FORGE_KERNEL(33);goto finish;}
        device=1;
    }
    for (int i=0;i<480;i++) {
        float x=device?mix[i]*volume:0;
        pcm[i]=!isfinite(x)?0:x>32767?32767:x<-32768?-32768:(int16_t)x;
    }
    if (copy_out(output.address,out,outSize)) {memcpy(renderer.cursor,next,count*sizeof(*next));rc=0;}
finish:
    free(in); free(out); free(next); return rc;
}

#if defined(__APPLE__) && !defined(FORGE_TEST)
static AudioQueueRef renderQueue;
static dispatch_source_t renderClock;
static U32 queuedAudio,queueRunning;
static void render_done(void *ctx,AudioQueueRef queue,AudioQueueBufferRef buf) {
    (void)ctx; AudioQueueFreeBuffer(queue,buf);
    __atomic_sub_fetch(&queuedAudio,1,__ATOMIC_RELEASE);
}
static void stop_renderer(void) {
    if (renderClock) {dispatch_source_cancel(renderClock);renderClock=nil;}
    if (renderQueue) {AudioQueueDispose(renderQueue,1);renderQueue=NULL;}
    queueRunning=0;
    __atomic_store_n(&queuedAudio,0,__ATOMIC_RELEASE);
    renderer.started=0;
}
static int start_renderer(void) {
    if (renderer.started) return 1;
    AudioStreamBasicDescription fmt={.mSampleRate=48000,.mFormatID=kAudioFormatLinearPCM,
        .mFormatFlags=kLinearPCMFormatFlagIsSignedInteger|kLinearPCMFormatFlagIsPacked,
        .mBytesPerPacket=4,.mFramesPerPacket=1,.mBytesPerFrame=4,.mChannelsPerFrame=2,.mBitsPerChannel=16};
    if (AudioQueueNewOutput(&fmt,render_done,NULL,NULL,NULL,0,&renderQueue)) return 0;
    renderClock=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0));
    if (!renderClock) {stop_renderer();return 0;}
    dispatch_source_set_timer(renderClock,DISPATCH_TIME_NOW,5000000,150000);
    dispatch_source_set_event_handler(renderClock,^{
        pthread_mutex_lock(&mutex);
        if (renderer.started) signal_reader(renderer.event);
        pthread_mutex_unlock(&mutex);
    });
    renderer.started=1;dispatch_resume(renderClock);return 1;
}
static int send_rendered_frame(const int16_t *pcm) {
    // Bound latency when a guest updates faster than the device can play.
    if (__atomic_load_n(&queuedAudio,__ATOMIC_ACQUIRE)>=8) return 1;
    AudioQueueBufferRef b=NULL;
    if (AudioQueueAllocateBuffer(renderQueue,960,&b)) return 0;
    memcpy(b->mAudioData,pcm,960); b->mAudioDataByteSize=960;
    __atomic_add_fetch(&queuedAudio,1,__ATOMIC_RELEASE);
    if (AudioQueueEnqueueBuffer(renderQueue,b,0,NULL)) {
        __atomic_sub_fetch(&queuedAudio,1,__ATOMIC_RELEASE);
        AudioQueueFreeBuffer(renderQueue,b);return 0;
    }
    if (!queueRunning && AudioQueueStart(renderQueue,NULL)) {stop_renderer();return 0;}
    queueRunning=1;
    return 1;
}
#endif
