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

void ForgeInstallTouchCamera(void *raw) {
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
}
