#import "LFPalette.h"
#import <math.h>

@implementation LFPalette

+ (instancetype)defaultPalette {
    LFPalette *p = [LFPalette new];
    p.activeColor = [UIColor colorWithWhite:1.0 alpha:1.0];
    p.inactiveColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    p.translationColor = [UIColor colorWithWhite:1.0 alpha:0.50];
    p.glowColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    return p;
}

static void LFRGBToHSV(CGFloat r, CGFloat g, CGFloat b,
                       CGFloat *h, CGFloat *s, CGFloat *v) {
    CGFloat maxC = MAX(r, MAX(g, b));
    CGFloat minC = MIN(r, MIN(g, b));
    CGFloat delta = maxC - minC;
    CGFloat hue = 0;
    if (delta > 0.0001) {
        if (maxC == r)      hue = fmodf(((g - b) / delta), 6.0f);
        else if (maxC == g) hue = ((b - r) / delta) + 2.0f;
        else                hue = ((r - g) / delta) + 4.0f;
        hue /= 6.0f;
        if (hue < 0) hue += 1.0f;
    }
    *h = hue;
    *s = maxC > 0.0001 ? delta / maxC : 0;
    *v = maxC;
}

+ (nullable instancetype)paletteFromArtworkData:(NSData *)data {
    if (!data.length) return nil;
    UIImage *img = [UIImage imageWithData:data];
    if (!img) return nil;

    const size_t side = 20;
    unsigned char *buf = calloc(side * side * 4, 1);
    if (!buf) return nil;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, side, side, 8, side * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(buf); return nil; }
    UIGraphicsPushContext(ctx);
    [img drawInRect:CGRectMake(0, 0, side, side)];
    UIGraphicsPopContext();
    CGContextRelease(ctx);

    CGFloat bestScore = -1, bestH = 0, bestS = 0, bestV = 0;
    CGFloat sumR = 0, sumG = 0, sumB = 0;
    for (size_t i = 0; i < side * side; i++) {
        CGFloat r = buf[i * 4] / 255.0, g = buf[i * 4 + 1] / 255.0, b = buf[i * 4 + 2] / 255.0;
        sumR += r; sumG += g; sumB += b;
        CGFloat h, s, v;
        LFRGBToHSV(r, g, b, &h, &s, &v);
        // 偏好「有颜色、不过暗、不过曝」的像素
        CGFloat score = s * (0.30 + v) * (v > 0.18 ? 1.0 : 0.0) * (v < 0.97 ? 1.0 : 0.5);
        if (score > bestScore) { bestScore = score; bestH = h; bestS = s; bestV = v; }
    }
    free(buf);

    LFPalette *p = [LFPalette new];
    if (bestScore <= 0.02) {
        // 封面是黑白/灰度：用白色，保证可读
        p.activeColor = [UIColor colorWithWhite:1.0 alpha:1.0];
        p.inactiveColor = [UIColor colorWithWhite:1.0 alpha:0.55];
        p.translationColor = [UIColor colorWithWhite:1.0 alpha:0.50];
    } else {
        CGFloat s = MAX(bestS, 0.62);
        CGFloat v = MAX(bestV, 0.92);
        p.activeColor = [UIColor colorWithHue:bestH saturation:MIN(s, 0.92) brightness:MIN(v, 1.0) alpha:1.0];
        p.inactiveColor = [UIColor colorWithWhite:1.0 alpha:0.55];
        p.translationColor = [UIColor colorWithWhite:1.0 alpha:0.48];
    }
    p.glowColor = [UIColor colorWithWhite:0.0 alpha:0.42];
    return p;
}

@end
