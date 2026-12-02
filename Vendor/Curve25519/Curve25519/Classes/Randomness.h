//
//  Randomness.h
//  AxolotlKit
//
//  Created by Frederic Jacobs on 21/07/14.
//  Copyright (c) 2014 Frederic Jacobs. All rights reserved.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface Randomness : NSObject

/**
 *  Generates a given number of cryptographically secure bytes using SecRandomCopyBytes.
 *
 *  @param numberBytes The number of bytes to be generated.
 *  @param error       Set (NSOSStatusErrorDomain) when the system did not deliver the bytes.
 *
 *  @return Random Bytes, or nil if the system random generator failed.
 */
+ (nullable NSData *)generateRandomBytes:(int)numberBytes error:(NSError **)error;

/// Tests only: makes every request fail as if the system generator returned an error.
+ (void)setFailsForTesting:(BOOL)fails;

@end

NS_ASSUME_NONNULL_END
