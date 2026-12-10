// テストで中継に送るバイト列。中継は中身を見ないので、意味の無いバイト列でよい。
#import <Foundation/Foundation.h>

static const BOOL kRelayInspects = NO;

static NSData *Bytes(uint8_t first, NSUInteger count) {
    NSMutableData *d = [NSMutableData dataWithLength:count];
    uint8_t *p = d.mutableBytes;
    for (NSUInteger i = 0; i < count; i++) p[i] = (uint8_t)(first + i);
    return d;
}

static NSData *SampleAllowed(void) { return Bytes(0x10, 9); }
static NSData *SampleBlocked(void) { return Bytes(0xA0, 9); }
static NSData *SampleAgain(void) { return Bytes(0x30, 9); }
