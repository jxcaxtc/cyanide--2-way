// iPhone Duo's inner screen shows two pages and turns one at a time (issue 305).
// Checks how far apart pages are taken to be, and that an animation waits while
// its page crosses the screen. Shares find_test.m's stand-ins.
#define main find_test_main
#import "find_test.m"
#undef main

@implementation CylTrack @end   // cylinder_recorder.m's, which isn't part of this

static CAKeyframeAnimation *keys(NSArray *values, NSArray *times)
{
    CAKeyframeAnimation *a = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    a.values = values; a.keyTimes = times;
    return a;
}

// The value at a scroll offset, as Core Animation would blend it.
static double at(CAAnimation *animation, double offset)
{
    CAKeyframeAnimation *a = (id)animation;
    const double t = (offset - (a.beginTime - 0.001)) / a.duration;
    if (t < 0 || t > 1) return -1;
    for (NSUInteger i = 1; i < a.keyTimes.count; i++) {
        const double t0 = a.keyTimes[i - 1].doubleValue, t1 = a.keyTimes[i].doubleValue;
        if (t > t1 || t1 == t0) continue;
        const double v0 = [a.values[i - 1] doubleValue], v1 = [a.values[i] doubleValue];
        return v0 + (v1 - v0) * (t - t0) / (t1 - t0);
    }
    return [a.values.lastObject doubleValue];
}

static bool near(double a, double b) { return fabs(a - b) < 1e-6; }

int main(void)
{
    @autoreleasepool {
        CylLayout l = { .screenWidth = 440 };
        CHECK(cyl_read_steps(&l, @[@660, @1100, @1540], 440, 440) && l.visible == 1 && l.step == 440, "iPhone: a turn is the screen's width");
        l = (CylLayout){ .screenWidth = 1032 };
        CHECK(cyl_read_steps(&l, @[@516, @1580], 1032, 1064) && l.visible == 1 && l.step == 1032, "a gap between full pages changes nothing");
        l = (CylLayout){ .screenWidth = 790 };
        CHECK(cyl_read_steps(&l, @[@987.5, @197.5, @592.5], 395, 395) && l.visible == 2 && l.step == 395, "Duo: two pages, half a screen a turn");
        l = (CylLayout){ .screenWidth = 790 };
        CHECK(cyl_read_steps(&l, @[@190, @600], 380, 410) && l.visible == 2 && l.step == 410, "and with a gap between them");
        l = (CylLayout){ .screenWidth = 790 };
        CHECK(cyl_read_steps(&l, @[@197.5], 395, 0) && l.visible == 2, "and with a single page");
        l = (CylLayout){ .screenWidth = 790 };
        CHECK(!cyl_read_steps(&l, @[@197.5, @592.5], 395, 200), "not while a page is between places");
        l = (CylLayout){ .screenWidth = 1000 };
        CHECK(!cyl_read_steps(&l, @[@200, @600], 400, 0), "not if pages don't come out even");

        NSArray *values = @[@0, @1, @0], *times = @[@0, @.5, @1];
        CylTrack *track = [CylTrack new];
        track.fade = keys(values, times);
        cyl_hold(track.fade, 1);
        CHECK([track.fade.values isEqual:values] && [track.fade.keyTimes isEqual:times], "one page to a screen: nothing waits");
        CAAnimation *a = cyl_animation(track, 3, 400, 1);
        CHECK(near(at(a, 800), 0) && near(at(a, 1200), 1) && near(at(a, 1600), 0), "in place once");

        for (int cut = 0; cut < 3; cut++) {
            track.fade = cut == 0 ? keys(values, times)
                       : cut == 1 ? keys(@[@0, @.6, @.4, @0], @[@0, @.5, @.5, @1])      // a cut in the middle
                                  : keys(@[@0, @.9, @.9, @0], @[@0, @.45, @.55, @1]);   // no key there
            cyl_hold(track.fade, 2);
            a = cyl_animation(track, 3, 400, 2);
            bool rests = true;
            for (double x = 801; x < 1200; x += 7) rests = rests && near(at(a, x), 1);
            CHECK(rests && near(at(a, 400), 0) && near(at(a, 1600), 0) && at(a, 600) < .7 && at(a, 1400) < .7,
                  "waits from the right half to the left, then leaves (%d)", cut);
            bool sorted = true;
            for (NSUInteger i = 1; i < track.fade.keyTimes.count; i++) sorted = sorted && track.fade.keyTimes[i].doubleValue >= track.fade.keyTimes[i - 1].doubleValue;
            CHECK(sorted && track.fade.values.count == track.fade.keyTimes.count, "its keyframes stay in order");
        }
        return gFailures ? 1 : 0;
    }
}
