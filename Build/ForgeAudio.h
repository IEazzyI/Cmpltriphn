// libnx audout:u legacy map-alias protocol. One DeviceOut stream per game.
#if defined(__APPLE__) && !defined(FORGE_TEST)
@import AudioToolbox;
static AudioQueueRef playback;
#endif
static struct {
    U64 tags[32], frames[32], played;
    U32 done[32], reader, started, head, count;
} sound;
static void wake_audio(void) {
    U32 i=sound.reader&31;
    if (sound.reader && events[i].reader==sound.reader) {
        events[i].ready=1; pthread_cond_broadcast(&changed);
    }
}
static void complete_pcm(U32 slot) {
    if (!sound.tags[slot] || sound.done[slot]) return;
    sound.done[slot]=1;
    sound.played+=sound.frames[slot];
    wake_audio();
}
static U32 release_pcm(U64 addr,U64 len,U64 *count) {
    if (len<8) return FORGE_KERNEL(115);
    U32 i=sound.head;
    *count=0;
    if (!sound.count || !sound.done[i]) return 0;
    if (!copy_out(addr,&sound.tags[i],8)) return FORGE_KERNEL(115);
    sound.tags[i]=0; sound.done[i]=0; sound.count--;
    sound.head=(i+1)%32; *count=1;
    if (sound.count && sound.done[sound.head]) wake_audio();
    return 0;
}
static int valid_pcm(const U64 b[5]) {
    return b[1] && b[3] && !(b[3]&3) && b[3]<=4194304 && b[4]<=b[2] &&
           b[3]<=b[2]-b[4] && b[1]+b[2]>=b[1];
}
#if defined(__APPLE__) && !defined(FORGE_TEST)
static U64 audioGeneration;
static void played_pcm(void *opaque,AudioQueueRef queue,AudioQueueBufferRef buffer) {
    U64 generation=(uintptr_t)opaque;
    U32 i=(U32)(uintptr_t)buffer->mUserData;
    AudioQueueFreeBuffer(queue,buffer);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0),^{
        pthread_mutex_lock(&mutex);
        if (generation==audioGeneration && i<32) complete_pcm(i);
        pthread_mutex_unlock(&mutex);
    });
}
static void close_pcm(void) {
    audioGeneration++;
    if (playback) AudioQueueDispose(playback,1);
    playback=NULL;
    memset(&sound,0,sizeof(sound));
}
static U32 start_pcm_device(void) {
    if (playback) return FORGE_KERNEL(105);
    AudioStreamBasicDescription format={
        .mSampleRate=48000, .mFormatID=kAudioFormatLinearPCM,
        .mFormatFlags=kLinearPCMFormatFlagIsSignedInteger|kLinearPCMFormatFlagIsPacked,
        .mBytesPerPacket=4,.mFramesPerPacket=1,.mBytesPerFrame=4,
        .mChannelsPerFrame=2,.mBitsPerChannel=16
    };
    OSStatus rc=AudioQueueNewOutput(&format,played_pcm,(void *)(uintptr_t)++audioGeneration,
                                    NULL,NULL,0,&playback);
    if (rc) { close_pcm(); return FORGE_KERNEL(33); }
    return 0;
}
static U32 submit_pcm(U64 tag,U64 addr,U64 len) {
    U64 b[5];
    if (!tag || len<sizeof(b) || !copy_in(b,addr,sizeof(b)) || !valid_pcm(b))
        return FORGE_KERNEL(115);
    if (sound.count==32) return FORGE_KERNEL(105);
    for (int j=0;j<32;j++) if (sound.tags[j]==tag) return FORGE_KERNEL(115);
    U32 i=(sound.head+sound.count)%32;
    AudioQueueBufferRef buf=NULL;
    if (AudioQueueAllocateBuffer(playback,(UInt32)b[3],&buf)) return FORGE_KERNEL(105);
    buf->mUserData=(void *)(uintptr_t)i;
    buf->mAudioDataByteSize=(UInt32)b[3];
    if (!copy_in(buf->mAudioData,b[1]+b[4],b[3]) || AudioQueueEnqueueBuffer(playback,buf,0,NULL)) {
        AudioQueueFreeBuffer(playback,buf); return FORGE_KERNEL(115);
    }
    sound.tags[i]=tag; sound.frames[i]=b[3]/4; sound.count++;
    return 0;
}
static U32 audio_cmd(State *s,U32 type,U32 cmd,volatile U32 *in,U32 bytes,
                     U64 addr,U64 len,U32 desc,volatile U32 *t) {
    U32 handle=0, rc=FORGE_KERNEL(33);
    U64 value=0;
    if (type==ForgeAudioManager && (cmd==0 || cmd==1)) {
        char name[256]="DeviceOut";
        if (desc!=2 || len<sizeof(name) || !copy_out(addr,name,sizeof(name))) return FORGE_KERNEL(115);
        if (!cmd) { value=1; rc=0; }
        else {
            if (bytes!=16 || (in[0] && in[0]!=48000) ||
                (in[1] && in[1]!=2 && in[1]!=0x20000)) return FORGE_KERNEL(115);
            rc=start_pcm_device();
            if (!rc) {
                handle=open_session(s,ForgeAudioStream);
                if (!handle) { close_pcm(); rc=FORGE_KERNEL(105); }
                else {
                    reply(t,0,handle,48000); t[1]=0x8000000c;
                    t[9]=2; t[10]=2; t[11]=1;
                    for (U32 i=12;i<16;i++) t[i]=0;
                    return 0;
                }
            }
        }
    } else if (type==ForgeAudioStream && playback) {
        if (!cmd) { value=!sound.started; rc=0; }
        else if (cmd==1 || cmd==2) {
            OSStatus status=cmd==1?AudioQueueStart(playback,NULL):AudioQueuePause(playback);
            if (!status) { sound.started=cmd==1; rc=0; }
        } else if (cmd==3 && desc==3 && bytes>=8)
            rc=submit_pcm(in[0]|((U64)in[1]<<32),addr,len);
        else if (cmd==4) {
            if (!sound.reader) {
                handle=open_session(s,EventReader);
                if (handle) {
                    sound.reader=handle; events[handle&31].reader=handle;
                    events[handle&31].writer=0; events[handle&31].ready=sound.done[sound.head];
                    rc=0;
                }
            }
        } else if (cmd==5 && desc==2) rc=release_pcm(addr,len,&value);
        else if (cmd==6 && bytes>=8) {
            U64 tag=in[0]|((U64)in[1]<<32);
            for (int j=0;j<32;j++) if (tag && sound.tags[j]==tag) value=1;
            rc=0;
        } else if (cmd==9 || cmd==10) { value=cmd==9?sound.count:sound.played; rc=0; }
    }
    reply(t,rc,handle,(U32)value);
    if (handle) t[2]=2;
    if (cmd==10) { t[1]=10; t[9]=value>>32; }
    return 0;
}
#endif
