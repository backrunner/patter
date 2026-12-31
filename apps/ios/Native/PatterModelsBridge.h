// Adapted for Patter from tabitomo (c) 2025 tabitomo, Apache-2.0. See Resources/Licenses.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface PatterModelsBridge : NSObject

+ (BOOL)isAvailable;

+ (BOOL)validateModel:(NSString *)modelId
             rootPath:(NSString *)rootPath
                error:(NSError **)error;

+ (nullable NSString *)transcribeFloat32PCM:(NSData *)pcmData
                                  sampleRate:(NSInteger)sampleRate
                                     modelId:(NSString *)modelId
                                    rootPath:(NSString *)rootPath
                                    language:(NSString *)language
                                        task:(NSString *)task
                                       useITN:(BOOL)useITN
                                       error:(NSError **)error;

+ (nullable NSArray<NSDictionary<NSString *, id> *> *)recognizeTextInImage:(CGImageRef)image
                                                                   modelId:(NSString *)modelId
                                                                  rootPath:(NSString *)rootPath
                                                                     error:(NSError **)error;

+ (void)unloadModel:(NSString *)modelId rootPath:(NSString *)rootPath;
+ (void)unloadAllModels;

@end

NS_ASSUME_NONNULL_END
