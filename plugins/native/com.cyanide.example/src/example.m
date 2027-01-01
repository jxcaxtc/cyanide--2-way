//
//  example.m — the smallest native plugin bundle that proves the pipeline.
//
//  Compiled into Cyanide by scripts/plugin_native_gen.py. Both methods run with
//  an open SpringBoard session, so everything in remote_objc.h / sb_walk.h is
//  available here; this sample stays out of SpringBoard entirely and only logs.
//

#import <Foundation/Foundation.h>
#import <stdio.h>

@interface CyanideExampleNativePlugin : NSObject
@end

@implementation CyanideExampleNativePlugin

+ (bool)apply
{
    printf("[NATIVEPLUGIN] example plugin applied\n");
    return true;
}

+ (bool)revert
{
    printf("[NATIVEPLUGIN] example plugin reverted\n");
    return true;
}

@end
