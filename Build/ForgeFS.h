// Private writable layer. Guest components are never resolved by an absolute
// host path. Every directory walk starts at an already opened game root.
#include <dirent.h>
#include <sys/statvfs.h>
#define FORGE_MISSING 0x202u
#define FORGE_EXISTS 0x402u
#define FORGE_LOCAL 0xffffffffu
#define FORGE_MOUNT 0xfffffffeu
#define FORGE_DIRECTORY 0xfffffffdu
typedef struct { char name[0x301]; Byte pad[3],type,reserved[3]; U64 size; } GuestEntry;
_Static_assert(sizeof(GuestEntry)==0x310,"FsDirectoryEntry");
typedef struct {
    int plusOne,parentPlusOne;
    U32 volume;
    char save[160];
    GuestEntry *rows;
    U32 count,capacity;
} OpenObject;
static OpenObject opened[256];

static void forget(U32 id) {
    if (opened[id].parentPlusOne) {
        for (U32 i=3;i<256;i++) if (opened[i].volume==id) forget(i);
        close(opened[id].parentPlusOne-1);
    }
    if (opened[id].plusOne) close(opened[id].plusOne-1);
    free(opened[id].rows);
    opened[id]=(OpenObject){0};
    io.objects[id]=io.cursors[id]=io.modes[id]=0;
}
static U32 vacant(void) {
    for (U32 i=3;i<256;i++) if (!io.objects[i]) return i;
    return 0;
}
static U32 fs_error(int e) {
    if (e==ENOENT || e==ENOTDIR) return FORGE_MISSING;
    if (e==EEXIST || e==ENOTEMPTY) return FORGE_EXISTS;
    return FORGE_KERNEL(115);
}
static int subdir(int parent,const char *name,int create) {
    if (create && mkdirat(parent,name,0700) && errno!=EEXIST) return -1;
    return openat(parent,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
}
static int game_root(const char *volume) {
    const char *tid=getenv("NXFORGE_NRO_TITLE");
    if (!tid || strlen(tid)!=16 || strspn(tid,"0123456789abcdefABCDEF")!=16) return -1;
#ifdef FORGE_TEST
    const char *home=getenv("FORGE_TEST_ROOT");
#else
    const char *home=[NSHomeDirectory() fileSystemRepresentation];
#endif
    if (!home) return -1;
    int root=open(home,O_RDONLY|O_DIRECTORY|O_CLOEXEC);
    const char *parts[]={"Library","Application Support","NXForgeGG",tid,volume};
    for (unsigned i=0;root>=0 && i<(volume?5u:4u);i++) {
        int next=subdir(root,parts[i],1);
        close(root); root=next;
    }
    return root;
}
static int path_text(U64 addr,U64 len,char out[0x302]) {
    if (!len || len>0x302 || !copy_in(out,addr,len) || !memchr(out,0,len) || out[0]!='/') return 0;
    size_t n=strlen(out);
    while (n>1 && out[n-1]=='/') out[--n]=0;
    for (char *p=out+1;*p;) {
        size_t k=strcspn(p,"/");
        if (!k || k>255 || (k==1 && *p=='.') || (k==2 && !memcmp(p,"..",2))) return 0;
        p+=k; if (*p) p++;
    }
    return 1;
}
// Materialize only directories already present in the read-only archive.
static int parent_fd(U32 id,char *path) {
    int fd=opened[id].plusOne-1;
    if (fd<0) return -1;
    fd=dup(fd);
    char *part=path+1, *slash;
    while (fd>=0 && (slash=strchr(part,'/'))) {
        *slash=0;
        int index=id==2?lookup(path):-1;
        int next=subdir(fd,part,index>=0 && !io.nodes[index].file);
        *slash='/'; close(fd); fd=next; part=slash+1;
    }
    return fd;
}
static int append_row(U32 id,const char *name,size_t len,U32 file,U64 size) {
    OpenObject *obj=&opened[id];
    if (!len || len>0x300 || memchr(name,'/',len) || memchr(name,0,len)) return 0;
    if (obj->count==obj->capacity) {
        U32 cap=obj->capacity?obj->capacity*2:16;
        if (cap>131072) return 0;
        GuestEntry *rows=realloc(obj->rows,cap*sizeof(*rows));
        if (!rows) return 0;
        obj->rows=rows; obj->capacity=cap;
    }
    GuestEntry *row=&obj->rows[obj->count++];
    memset(row,0,sizeof(*row));
    memcpy(row->name,name,len); row->type=file;
    if (file && !(io.modes[id]>>31)) row->size=size;
    return 1;
}
static int snapshot(U32 id,int fd,int idx) {
    U32 mode=io.modes[id];
    if (idx>=0) {
        Node d=io.nodes[idx];
        if (d.file || d.a>io.count || d.b>io.count-d.a) return 0;
        for (U64 i=d.a;i<d.a+d.b;i++) {
            Node f=io.nodes[i];
            if ((U64)f.name+f.len>io.poolSize || f.len>0x300 || f.file>1) return 0;
            if (!(mode&(f.file?2:1))) continue;
            const char *name=(char *)(io.nodes+io.count)+f.name;
            if (!append_row(id,name,f.len,f.file,f.b)) return 0;
            struct stat st;
            if (fd>=0 && !fstatat(fd,opened[id].rows[opened[id].count-1].name,&st,AT_SYMLINK_NOFOLLOW))
                opened[id].count--;
        }
    }
    if (fd<0) return 1;
    int duplicate=dup(fd);
    if (duplicate<0) return 0;
    DIR *dir=fdopendir(duplicate);
    if (!dir) { close(duplicate); return 0; }
    int ok=1; struct dirent *e;
    rewinddir(dir);
    for (;;) {
        errno=0; e=readdir(dir);
        if (!e) { if (errno) ok=0; break; }
        if (!strcmp(e->d_name,".") || !strcmp(e->d_name,"..")) continue;
        struct stat st;
        if (fstatat(fd,e->d_name,&st,AT_SYMLINK_NOFOLLOW)) { ok=0; break; }
        int file=S_ISREG(st.st_mode);
        if ((!file && !S_ISDIR(st.st_mode)) || !(mode&(file?2:1))) continue;
        if (!append_row(id,e->d_name,strlen(e->d_name),file,st.st_size)) { ok=0; break; }
    }
    closedir(dir); return ok;
}
static U32 local_call(U32 id,U32 cmd,volatile U32 *in,U32 bytes,U64 addr,U64 len,U32 desc,U64 *out) {
    OpenObject *obj=&opened[id];
    if (io.objects[id]==FORGE_DIRECTORY) {
        if (cmd==1) { *out=obj->count; return 0; }
        if (cmd!=0 || desc!=2) return FORGE_KERNEL(33);
        U64 count=obj->count-io.cursors[id];
        if (count>len/sizeof(GuestEntry)) count=len/sizeof(GuestEntry);
        if (count && !copy_out(addr,obj->rows+io.cursors[id],count*sizeof(GuestEntry))) return FORGE_KERNEL(115);
        io.cursors[id]+=count; *out=count; return 0;
    }
    int fd=obj->plusOne-1; struct stat st;
    if (fd<0 || fstat(fd,&st)) return FORGE_KERNEL(114);
    U32 mode=io.modes[id];
    if (cmd==4) { *out=st.st_size; return 0; }
    if (cmd==2) return fsync(fd)?FORGE_KERNEL(115):0;
    if (cmd==3 && bytes==8 && (mode&2)) {
        U64 size=in[0]|((U64)in[1]<<32);
        return size>INT64_MAX || ftruncate(fd,size)?FORGE_KERNEL(115):0;
    }
    if (bytes!=24 || !((cmd==0 && desc==2 && (mode&1)) || (cmd==1 && desc==3 && (mode&2)))) return FORGE_KERNEL(33);
    U64 pos=in[2]|((U64)in[3]<<32),size=in[4]|((U64)in[5]<<32);
    if (pos>INT64_MAX || size>INT64_MAX-pos || size>len || addr+size<addr || (!addr && size)) return FORGE_KERNEL(115);
    if (cmd && pos+size>(U64)st.st_size && !(mode&4)) return FORGE_KERNEL(115);
    U64 done=0;
    while (done<size) {
        size_t chunk=size-done>1048576?1048576:size-done;
        ssize_t n=cmd?pwrite(fd,(void *)(addr+done),chunk,pos+done):pread(fd,(void *)(addr+done),chunk,pos+done);
        if (n<0 && errno==EINTR) continue;
        if (!cmd && !n) break;
        if (n<=0) return FORGE_KERNEL(115);
        done+=n;
    }
    if (!cmd) *out=done;
    return cmd && (in[0]&1) && fsync(fd)?FORGE_KERNEL(115):0;
}
static int copy_base(int parent,const char *name,Node f) {
    int fd=openat(parent,name,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);
    if (fd<0) return -1;
    Byte *buf=malloc(65536);
    U64 off=0;
    while (buf && off<f.b) {
        size_t n=f.b-off>65536?65536:f.b-off;
        if (pread(io.fd,buf,n,f.a+off)!=(ssize_t)n || pwrite(fd,buf,n,off)!=(ssize_t)n) break;
        off+=n;
    }
    free(buf);
    if (off==f.b && !fsync(fd)) return fd;
    close(fd); unlinkat(parent,name,0); return -1;
}
static int clear_tree(int fd,unsigned depth) {
    if (depth>64) return -1;
    int copy=dup(fd);
    if (copy<0) return -1;
    DIR *dir=fdopendir(copy);
    if (!dir) { close(copy); return -1; }
    int rc=0;
    for (;;) {
        errno=0;
        struct dirent *e=readdir(dir);
        if (!e) { if (errno) rc=-1; break; }
        const char *n=e->d_name;
        if (!strcmp(n,".") || !strcmp(n,"..")) continue;
        struct stat st;
        if (fstatat(fd,n,&st,AT_SYMLINK_NOFOLLOW)) { rc=-1; break; }
        if (S_ISDIR(st.st_mode)) {
            int sub=subdir(fd,n,0);
            if (sub<0) { rc=-1; break; }
            rc=clear_tree(sub,depth+1); close(sub);
            if (rc || unlinkat(fd,n,AT_REMOVEDIR)) { rc=-1; break; }
        } else if (!S_ISREG(st.st_mode) || unlinkat(fd,n,0)) { rc=-1; break; }
    }
    closedir(dir); return rc;
}
// Only save-data mounts use a working tree. The public SD volume remains
// write-through. A snapshot is durable before the committed tree is replaced.
static int erase_snapshot(int root,const char *name) {
    int d=subdir(root,name,0);
    if (d<0) return errno==ENOENT?0:-1;
    int rc=clear_tree(d,0); close(d);
    return rc?rc:unlinkat(root,name,AT_REMOVEDIR);
}
static int clone_regular(int src,int dst,const char *name) {
    int a=openat(src,name,O_RDONLY|O_NOFOLLOW|O_CLOEXEC);
    if (a<0) return -1;
    int b=openat(dst,name,O_CREAT|O_EXCL|O_WRONLY|O_NOFOLLOW|O_CLOEXEC,0600);
    if (b<0) {close(a); return -1;}
    Byte *buf=malloc(65536);
    int rc=-1;
    while (buf) {
        ssize_t n=read(a,buf,65536);
        if (n<0 && errno==EINTR) continue;
        if (!n) {rc=fsync(b); break;}
        if (n<0) break;
        ssize_t k=0;
        while (k<n) {
            ssize_t m=write(b,buf+k,n-k);
            if (m<0 && errno==EINTR) continue;
            if (m<=0) break;
            k+=m;
        }
        if (k<n) break;
    }
    free(buf); close(a);
    if (close(b)) rc=-1;
    return rc;
}
static int snapshot_tree(int src,int dst,unsigned depth) {
    if (depth>64) return -1;
    int fd=subdir(src,".",0);
    if (fd<0) return -1;
    DIR *d=fdopendir(fd);
    if (!d) {close(fd);return -1;}
    int rc=-1;
    for (;;) {
        errno=0; struct dirent *e=readdir(d);
        if (!e) { if (!errno) rc=fsync(dst); break; }
        const char *n=e->d_name;
        if (!strcmp(n,".") || !strcmp(n,"..")) continue;
        struct stat st;
        if (fstatat(src,n,&st,AT_SYMLINK_NOFOLLOW)) break;
        if (S_ISDIR(st.st_mode)) {
            int a=subdir(src,n,0), b=subdir(dst,n,1);
            int failed=a<0 || b<0 || snapshot_tree(a,b,depth+1);
            if (a>=0) close(a);
            if (b>=0) close(b);
            if (failed) break;
        } else if (!S_ISREG(st.st_mode) || clone_regular(src,dst,n)) break;
    }
    closedir(d); return rc;
}
static int begin_save(U32 id,const char *name) {
    for (U32 i=3;i<256;i++) if (!strcmp(opened[i].save,name)) return -1;
    int root=game_root(NULL);
    if (root<0) return -1;
    char work[192],prev[192];
    snprintf(work,sizeof(work),"%s.work",name);
    snprintf(prev,sizeof(prev),"%s.prev",name);
    int src=subdir(root,name,0);
    if (src<0 && errno==ENOENT) {
        if (renameat(root,prev,root,name) && errno!=ENOENT) { close(root); return -1; }
        src=subdir(root,name,1);
    }
    int dst=-1;
    if (src>=0 && !erase_snapshot(root,work)) {
        dst=subdir(root,work,1);
        if (dst>=0 && snapshot_tree(src,dst,0)) { close(dst); dst=-1; }
    }
    if (src>=0) close(src);
    if (dst<0) close(root);
    else {
        opened[id].parentPlusOne=root+1;
        snprintf(opened[id].save,sizeof(opened[id].save),"%s",name);
    }
    return dst;
}
static U32 commit_save(U32 id) {
    OpenObject *mount=&opened[id];
    int parent=mount->parentPlusOne-1;
    const char *name=mount->save;
    char next[192],prev[192];
    snprintf(next,sizeof(next),"%s.next",name);
    snprintf(prev,sizeof(prev),"%s.prev",name);
    if (erase_snapshot(parent,next)) return FORGE_KERNEL(115);
    int dst=subdir(parent,next,1);
    if (dst<0) return FORGE_KERNEL(115);
    int rc=snapshot_tree(mount->plusOne-1,dst,0);
    close(dst);
    if (rc) return FORGE_KERNEL(115);
    // Recover a failed publication before pruning the prior version.
    struct stat st;
    if (fstatat(parent,name,&st,AT_SYMLINK_NOFOLLOW) &&
        (errno!=ENOENT || renameat(parent,prev,parent,name))) return FORGE_KERNEL(115);
    if (erase_snapshot(parent,prev) || renameat(parent,name,parent,prev)) return FORGE_KERNEL(115);
    if (renameat(parent,next,parent,name)) {
        (void)renameat(parent,prev,parent,name);
        return FORGE_KERNEL(115);
    }
    if (fsync(parent)) return FORGE_KERNEL(115);
    (void)erase_snapshot(parent,prev);
    return 0;
}

static U32 volume_path(U32 id,U32 cmd,volatile U32 *in,U32 bytes,char *path,char *to,U32 *child,U64 *out) {
    int idx=id==2?lookup(path):-1;
    const char *name=strrchr(path,'/')+1;
    int root=!*name;
    if (root && cmd!=7 && cmd!=9 && cmd!=11 && cmd!=12) return FORGE_KERNEL(115);
    int parent=parent_fd(id,path);
    struct stat st;
    int local=parent>=0 && !fstatat(parent,root?".":name,&st,AT_SYMLINK_NOFOLLOW);
    int file=local?S_ISREG(st.st_mode):(idx>=0 && io.nodes[idx].file);
    U32 rc=FORGE_KERNEL(115);
    if (local && !file && !S_ISDIR(st.st_mode)) goto end;
    if (cmd==11 || cmd==12) {
        struct statvfs stat;
        if (!fstatvfs(opened[id].plusOne-1,&stat)) {
            *out=(U64)stat.f_frsize*(cmd==11?stat.f_bavail:stat.f_blocks); rc=0;
        }
        goto end;
    }
    if (cmd==0 || cmd==2) {
        if (local || idx>=0) {rc=FORGE_EXISTS; goto end;}
        if (parent<0) {rc=FORGE_MISSING; goto end;}
        if (cmd==2) { rc=mkdirat(parent,name,0700)?fs_error(errno):0; goto end; }
        if (bytes!=16) goto end;
        U64 size=in[2]|((U64)in[3]<<32);
        if (size>INT64_MAX) goto end;
        int fd=openat(parent,name,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);
        if (fd<0) { rc=fs_error(errno); goto end; }
        if (ftruncate(fd,size)) unlinkat(parent,name,0); else rc=0;
        close(fd); goto end;
    }
    if (!local && idx<0) { rc=FORGE_MISSING; goto end; }
    if (cmd==7) { *out=file; rc=0; goto end; }
    if (cmd==8 || cmd==9) {
        if (bytes<4 || !(in[0]&3) || (cmd==8)!=file) goto end;
        U32 obj=vacant();
        if (!obj) {rc=FORGE_KERNEL(105); goto end;}
        io.modes[obj]=in[0]; io.cursors[obj]=0;
        if (cmd==9) {
            int fd=local?subdir(parent,root?".":name,0):-1;
            int ok=(!local || fd>=0) && snapshot(obj,fd,idx);
            if (fd>=0) close(fd);
            if (!ok) { forget(obj); goto end; }
            io.objects[obj]=FORGE_DIRECTORY;
        } else if (!local && !(in[0]&2)) {
            io.objects[obj]=idx+1;
        } else {
            if (parent<0) goto end;
            int fd=local?openat(parent,name,((in[0]&2)?O_RDWR:O_RDONLY)|O_NOFOLLOW|O_CLOEXEC):
                         copy_base(parent,name,io.nodes[idx]);
            if (fd<0) goto end;
            opened[obj].plusOne=fd+1; io.objects[obj]=FORGE_LOCAL;
        }
        opened[obj].volume=id;
        *child=obj; rc=0; goto end;
    }
    // A packaged resource cannot be renamed/deleted through the save volume.
    if (!local || idx>=0) {rc=FORGE_KERNEL(33); goto end;}
    if ((cmd==1 && file) || (cmd==3 && !file)) {
        rc=unlinkat(parent,name,file?0:AT_REMOVEDIR)?fs_error(errno):0;
    } else if ((cmd==4 || cmd==13) && !file) {
        int fd=subdir(parent,name,0);
        if (fd>=0) {
            if (!clear_tree(fd,0) && (cmd==13 || !unlinkat(parent,name,AT_REMOVEDIR))) rc=0;
            close(fd);
        }
    } else if ((cmd==5 || cmd==6) && (cmd==5)==file && to && to[1]) {
        int dst=parent_fd(id,to);
        const char *leaf=strrchr(to,'/')+1;
        if (dst<0) {rc=FORGE_MISSING; goto end;}
        if ((id==2 && lookup(to)>=0) || !fstatat(dst,leaf,&st,AT_SYMLINK_NOFOLLOW)) rc=FORGE_EXISTS;
        else if (errno==ENOENT) rc=renameat(parent,name,dst,leaf)?fs_error(errno):0;
        close(dst);
    }
end:
    if (parent>=0) close(parent);
    return rc;
}
