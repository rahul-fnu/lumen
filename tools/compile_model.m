#import <CoreML/CoreML.h>
#import <Foundation/Foundation.h>
#include <stdio.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 3) {
            fprintf(stderr, "Usage: compile-model input.mlpackage output.mlmodelc\n");
            return 1;
        }
        NSURL *source = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
        NSURL *destination = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]];
        NSError *error = nil;
        NSURL *compiled = [MLModel compileModelAtURL:source error:&error];
        if (!compiled) {
            fprintf(stderr, "Core ML compilation failed: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }

        // Core ML returns a temporary directory. Keep the previous build until
        // its replacement is ready.
        NSFileManager *files = NSFileManager.defaultManager;
        BOOL installed;
        if ([files fileExistsAtPath:destination.path]) {
            installed = [files replaceItemAtURL:destination withItemAtURL:compiled
                                backupItemName:nil options:0 resultingItemURL:NULL error:&error];
        } else {
            installed = [files moveItemAtURL:compiled toURL:destination error:&error];
        }
        if (!installed) {
            fprintf(stderr, "Cannot install compiled model: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        return 0;
    }
}
