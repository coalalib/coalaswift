//
//  Randomness.m
//  AxolotlKit
//
//  Created by Frederic Jacobs on 21/07/14.
//  Copyright (c) 2014 Frederic Jacobs. All rights reserved.
//

#import "Randomness.h"

static BOOL failsForTesting = NO;

@implementation Randomness

+ (nullable NSData *)generateRandomBytes:(int)numberBytes error:(NSError **)error {
    /* used to generate db master key, and to generate signaling key, both at install */
    NSMutableData* randomBytes = [NSMutableData dataWithLength:numberBytes];
    int err = failsForTesting ? errSecAllocate : SecRandomCopyBytes(kSecRandomDefault,numberBytes,[randomBytes mutableBytes]);
    if (err != errSecSuccess || [randomBytes length] != (NSUInteger)numberBytes) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:err userInfo:nil];
        }
        return nil;
    }
    return [NSData dataWithData:randomBytes];
}

+ (void)setFailsForTesting:(BOOL)fails {
    failsForTesting = fails;
}

@end
