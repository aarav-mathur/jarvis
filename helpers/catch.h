#import <Foundation/Foundation.h>
/// Swift can't catch Objective-C exceptions (AVAudioEngine throws them when the mic changes under it).
/// Runs the block and returns the reason if it threw, else nil.
NSString * _Nullable JVCatch(void (NS_NOESCAPE ^ _Nonnull block)(void));
