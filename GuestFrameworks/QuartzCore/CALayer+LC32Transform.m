// SPDX-License-Identifier: Apache-2.0
#import <QuartzCore/QuartzCore.h>
#import <LC32/LC32.h>

@implementation CALayer (LC32Transform)

// Route CATransform3D through NSValue+LC32Bytes KVC boxing so the 16-component
// matrix converts cleanly between 32-bit float and 64-bit double layouts
// without overflowing the bridge trampoline's 8 FP argument registers.
- (CATransform3D)transform {
    id value = [self valueForKey:@"transform"];
    return [value isKindOfClass:[NSValue class]]
        ? [value CATransform3DValue]
        : CATransform3DIdentity;
}

- (void)setTransform:(CATransform3D)transform {
    [self setValue:[NSValue valueWithCATransform3D:transform]
            forKey:@"transform"];
}

- (CATransform3D)sublayerTransform {
    id value = [self valueForKey:@"sublayerTransform"];
    return [value isKindOfClass:[NSValue class]]
        ? [value CATransform3DValue]
        : CATransform3DIdentity;
}

- (void)setSublayerTransform:(CATransform3D)transform {
    [self setValue:[NSValue valueWithCATransform3D:transform]
            forKey:@"sublayerTransform"];
}

- (CGPathRef)shadowPath {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(shadowPath), NO);
    return (__bridge CGPathRef)LC32ReturnBorrowedGuestObject(
        LC32InvokeHostObjectSelector(self.host_self, selector, (uint64_t)0));
}

- (void)setShadowPath:(CGPathRef)shadowPath {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(setShadowPath:), NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [(__bridge id)shadowPath host_self], (uint64_t)0);
}

@end

@implementation CAShapeLayer (LC32Path)

- (CGPathRef)path {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(path), NO);
    return (__bridge CGPathRef)LC32ReturnBorrowedGuestObject(
        LC32InvokeHostObjectSelector(self.host_self, selector, (uint64_t)0));
}

- (void)setPath:(CGPathRef)path {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(setPath:), NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [(__bridge id)path host_self], (uint64_t)0);
}

@end

@implementation CAKeyframeAnimation (LC32Path)

- (CGPathRef)path {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(path), NO);
    return (__bridge CGPathRef)LC32ReturnBorrowedGuestObject(
        LC32InvokeHostObjectSelector(self.host_self, selector, (uint64_t)0));
}

- (void)setPath:(CGPathRef)path {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(setPath:), NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [(__bridge id)path host_self], (uint64_t)0);
}

@end

@implementation CAReplicatorLayer (LC32Transform)

- (CATransform3D)instanceTransform {
    id value = [self valueForKey:@"instanceTransform"];
    return [value isKindOfClass:[NSValue class]]
        ? [value CATransform3DValue]
        : CATransform3DIdentity;
}

- (void)setInstanceTransform:(CATransform3D)transform {
    [self setValue:[NSValue valueWithCATransform3D:transform]
            forKey:@"instanceTransform"];
}

@end

@implementation CATextLayer (LC32Font)

- (CFTypeRef)font {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(font), NO);
    return (__bridge CFTypeRef)LC32ReturnBorrowedGuestObject(
        LC32InvokeHostObjectSelector(self.host_self, selector, (uint64_t)0));
}

- (void)setFont:(CFTypeRef)font {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(setFont:), NO);
    LC32InvokeHostSelector(self.host_self, selector,
        font ? [(__bridge id)font host_self] : (uint64_t)0, (uint64_t)0);
}

@end
