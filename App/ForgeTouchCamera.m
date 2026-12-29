#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <string.h>

// DmGamepad assigns each finger to one control before computing its axes.
// Adapt only its camera finger, leaving button ownership and multitouch to the pad.
@interface ForgeTouchCamera : NSObject
@property(nonatomic, weak) UIView *pad;
@property(nonatomic, weak) UITouch *finger;
@property(nonatomic, weak) UITouch *surfaceFinger;
@property(nonatomic) CGPoint point;
@property(nonatomic) CGPoint output;
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic) CADisplayLink *clock;
@end

@implementation ForgeTouchCamera
- (void)stop {
    [_clock invalidate];
    _clock = nil;
    _output = CGPointZero;
}
- (void)tick:(CADisplayLink *)clock {
    UIView *pad = _pad;
    if (!pad) { [self stop]; return; }
    if (CACurrentMediaTime() - _timestamp >= 0.035) {
        [self stop];
        ((void (*)(id, SEL))objc_msgSend)(pad, sel_registerName("recompute"));
    }
}
@end

static char cameraKey;
static IMP originalOffset;
static ptrdiff_t fingersOffset;

static CGPoint cameraOffset(UIView *pad, SEL command, int index) {
    if (index != 1)
        return ((CGPoint (*)(id, SEL, int))originalOffset)(pad, command, index);

    ForgeTouchCamera *camera = objc_getAssociatedObject(pad, &cameraKey);
    __unsafe_unretained UITouch *finger = nil;
    memcpy(&finger, (const char *)(__bridge const void *)pad + fingersOffset + sizeof(id), sizeof(id));
    if (camera.surfaceFinger) finger = camera.surfaceFinger;
    if (!finger) {
        camera.finger = nil;
        [camera stop];
        return CGPointZero;
    }
    CGPoint point = [finger locationInView:pad];
    NSTimeInterval now = finger.timestamp;
    if (finger != camera.finger) {
        [camera stop];
        camera.finger = finger;
        camera.point = point;
        camera.timestamp = now;
        return CGPointZero;
    }
    NSTimeInterval dt = now - camera.timestamp;
    if (dt <= 0) return camera.output;
    CGFloat dx = point.x - camera.point.x, dy = point.y - camera.point.y;
    camera.point = point;
    camera.timestamp = now;
    CGFloat distance = hypot(dx, dy);
    if (distance < 0.001) { [camera stop]; return CGPointZero; }

    CGFloat radius = ((CGFloat (*)(id, SEL, int))objc_msgSend)(pad, sel_registerName("stickR:"), 1);
    CGFloat speed = MIN(1.0, distance / (MAX(dt, 1.0 / 240) * 650.0));
    CGFloat length = radius * (0.10 + 0.90 * speed);
    camera.output = CGPointMake(dx / distance * length, dy / distance * length);
    if (!camera.clock) {
        camera.clock = [CADisplayLink displayLinkWithTarget:camera selector:@selector(tick:)];
        [camera.clock addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
    return camera.output;
}

@interface ForgeControlSurface : UIView
@property(nonatomic,weak) UIView *pad;
@property(nonatomic,strong) NSMapTable *owners;
@property(nonatomic) ptrdiff_t keysOffset;
@property(nonatomic,strong) UIButton *editButton;
@property(nonatomic) BOOL editing;
@property(nonatomic,weak) UITouch *drag;
@property(nonatomic) NSInteger draggedKey;
@property(nonatomic) CGPoint grab;
@property(nonatomic,copy) NSString *profile;
@property(nonatomic,strong) NSMutableDictionary *positions;
@end

@implementation ForgeControlSurface

- (CAShapeLayer *)key:(NSInteger)i {
    __unsafe_unretained CAShapeLayer *layer = nil;
    memcpy(&layer, (const char *)(__bridge const void *)self.pad + self.keysOffset + i*sizeof(id), sizeof(id));
    return layer;
}
- (NSString *)slot:(NSInteger)i {
    return [NSString stringWithFormat:@"%c%ld", self.bounds.size.width >= self.bounds.size.height ? 'L' : 'P', (long)i];
}
- (void)applyPosition:(NSInteger)i {
    CAShapeLayer *key = [self key:i];
    if (!key.path) return;
    NSArray *xy = self.positions[[self slot:i]];
    CGFloat dx = 0, dy = 0;
    if (xy.count == 2) {
        CGRect box = CGPathGetBoundingBox(key.path);
        CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
        CGFloat x = MAX(box.size.width/2, MIN(w-box.size.width/2, [xy[0] doubleValue]*w));
        CGFloat y = MAX(box.size.height/2, MIN(h-box.size.height/2, [xy[1] doubleValue]*h));
        dx = x-CGRectGetMidX(box); dy = y-CGRectGetMidY(box);
    }
    key.affineTransform = CGAffineTransformMakeTranslation(dx,dy);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.editButton.frame = CGRectMake(self.safeAreaInsets.left+6,self.safeAreaInsets.top+5,84,36);
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (NSInteger i=0; i<16; i++) [self applyPosition:i];
    [CATransaction commit];
}
- (NSInteger)keyAt:(CGPoint)p original:(BOOL)original {
    NSInteger best = -1;
    CGFloat nearest = CGFLOAT_MAX;
    for (NSInteger i=0; i<16; i++) {
        CAShapeLayer *key = [self key:i];
        if (!key.path || key.hidden || key.superlayer.hidden) continue;
        CGPoint q = original ? p : [key convertPoint:p fromLayer:self.pad.layer];
        CGRect box = CGPathGetBoundingBox(key.path);
        BOOL inside = CGPathContainsPoint(key.path,NULL,q,false);
        if (!inside && !CGRectContainsPoint(CGRectInset(box,-3,-3),q)) continue;
        CGFloat distance = hypot(q.x-CGRectGetMidX(box),q.y-CGRectGetMidY(box));
        if (inside) distance -= 1000;
        if (distance < nearest) { best=i; nearest=distance; }
    }
    return best;
}
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)event {
    if (!self.pad || self.hidden || !CGRectContainsPoint(self.bounds,p)) return nil;
    CAShapeLayer *first = [self key:0];
    if (!first || first.hidden || first.superlayer.hidden) return nil;
    if (CGRectContainsPoint(self.editButton.frame,p)) return self.editButton;
    if (self.editing || [self keyAt:p original:NO]>=0) return self;
    SEL home = sel_registerName("stickHome"), radius = sel_registerName("stickR:");
    if ([self.pad respondsToSelector:home]) {
        CGPoint c = ((CGPoint (*)(id,SEL))objc_msgSend)(self.pad,home);
        CGFloat r = ((CGFloat (*)(id,SEL,int))objc_msgSend)(self.pad,radius,0);
        if (hypot(p.x-c.x,p.y-c.y)<=r*1.4) return nil;
    }
    return p.x >= CGRectGetMidX(self.bounds) || [self keyAt:p original:YES]>=0 ? self : nil;
}
- (void)publish {
    ((void (*)(id,SEL))objc_msgSend)(self.pad,sel_registerName("recompute"));
}
- (void)toggle {
    self.editing = !self.editing;
    [self.editButton setTitle:self.editing ? @"Готово" : @"Править" forState:UIControlStateNormal];
    if (!self.editing) [NSUserDefaults.standardUserDefaults setObject:self.positions forKey:self.profile];
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    ForgeTouchCamera *camera = objc_getAssociatedObject(self.pad,&cameraKey);
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        NSInteger i = [self keyAt:p original:NO];
        if (self.editing) {
            if (self.drag || i<0) continue;
            self.drag=t; self.draggedKey=i;
            CAShapeLayer *k=[self key:i]; CGRect box=CGPathGetBoundingBox(k.path);
            CGPoint c=[self.pad.layer convertPoint:CGPointMake(CGRectGetMidX(box),CGRectGetMidY(box)) fromLayer:k];
            self.grab=CGPointMake(c.x-p.x,c.y-p.y);
        } else if (i>=0) {
            [self.owners setObject:@(4 | (i<<8)) forKey:t];
        } else if (p.x>=CGRectGetMidX(self.bounds) && !camera.surfaceFinger) {
            camera.surfaceFinger=t;
        }
    }
    [self publish];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.editing && self.drag && [touches containsObject:self.drag]) {
        CGPoint p=[self.drag locationInView:self];
        self.positions[[self slot:self.draggedKey]]=@[@((p.x+self.grab.x)/self.bounds.size.width), @((p.y+self.grab.y)/self.bounds.size.height)];
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        [self applyPosition:self.draggedKey]; [CATransaction commit];
    }
    [self publish];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    ForgeTouchCamera *camera=objc_getAssociatedObject(self.pad,&cameraKey);
    for (UITouch *t in touches) {
        [self.owners removeObjectForKey:t];
        if (camera.surfaceFinger==t) camera.surfaceFinger=nil;
        if (self.drag==t) self.drag=nil;
    }
    [self publish];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}
@end

void ForgeInstallTouchCamera(void *raw, NSString *gameID) {
    UIView *pad = (__bridge UIView *)raw;
    if (!pad || objc_getAssociatedObject(pad, &cameraKey)) return;
    Class base = object_getClass(pad);
    SEL offset = sel_registerName("knobOffset:");
    Method method = class_getInstanceMethod(base, offset);
    Ivar fingers = class_getInstanceVariable(base, "_stick");
    if (!method || !fingers || strncmp(ivar_getTypeEncoding(fingers), "[2@", 3) != 0 ||
        ![pad respondsToSelector:sel_registerName("recompute")] ||
        ![pad respondsToSelector:sel_registerName("stickR:")]) return;
    static Class cameraClass;
    if (!cameraClass) {
        cameraClass = objc_allocateClassPair(base, "ForgeCameraGamepad", 0);
        if (!cameraClass) return;
        fingersOffset = ivar_getOffset(fingers);
        originalOffset = method_getImplementation(method);
        class_addMethod(cameraClass, offset, (IMP)cameraOffset, method_getTypeEncoding(method));
        objc_registerClassPair(cameraClass);
    }
    if (class_getSuperclass(cameraClass) != base) return;
    ForgeTouchCamera *camera = [ForgeTouchCamera new];
    camera.pad = pad;
    objc_setAssociatedObject(pad, &cameraKey, camera, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    object_setClass(pad, cameraClass);
    Ivar keys = class_getInstanceVariable(base, "_key");
    Ivar owners = class_getInstanceVariable(base, "_owner");
    if (!keys || !owners || strncmp(ivar_getTypeEncoding(keys),"[16@",4)!=0) return;
    ForgeControlSurface *surface = [[ForgeControlSurface alloc] initWithFrame:pad.bounds];
    surface.pad = pad;
    surface.keysOffset = ivar_getOffset(keys);
    surface.owners = object_getIvar(pad, owners);
    surface.profile = [@"ForgeControls." stringByAppendingString:gameID ?: NSBundle.mainBundle.bundleIdentifier ?: @"default"];
    surface.positions = [[NSUserDefaults.standardUserDefaults dictionaryForKey:surface.profile] mutableCopy] ?: [NSMutableDictionary dictionary];
    surface.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    surface.multipleTouchEnabled = YES;
    surface.editButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [surface.editButton setTitle:@"Править" forState:UIControlStateNormal];
    surface.editButton.accessibilityLabel = @"Изменить расположение кнопок";
    [surface.editButton addTarget:surface action:@selector(toggle) forControlEvents:UIControlEventTouchUpInside];
    [surface addSubview:surface.editButton];
    [pad insertSubview:surface atIndex:0];
}
