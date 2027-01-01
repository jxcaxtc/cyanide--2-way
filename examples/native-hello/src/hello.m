//
//  hello.m — a native plugin bundle's source, at its smallest.
//
//  The class name here must match "native.class" in bundle.json. Both methods
//  run with an open SpringBoard session, so remote_objc.h and sb_walk.h are
//  available; this sample only logs.
//

#import <Foundation/Foundation.h>
#import <stdio.h>

@interface CyanideHelloNativePlugin : NSObject
@end

@implementation CyanideHelloNativePlugin

+ (bool)apply
{
    printf("[NATIVEPLUGIN] hello from a native bundle\n");
    return true;
}

+ (bool)revert
{
    printf("[NATIVEPLUGIN] hello reverted\n");
    return true;
}

@end
