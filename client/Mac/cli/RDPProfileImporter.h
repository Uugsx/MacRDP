#import <Foundation/Foundation.h>

@interface RDPProfileImporter : NSObject

+ (NSDictionary *)profileFromRDPFileURL:(NSURL *)url error:(NSError **)error;

@end
