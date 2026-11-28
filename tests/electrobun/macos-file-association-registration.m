#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#include <unistd.h>

static NSArray<NSString *> *editorHandlers(void) {
    return CFBridgingRelease(LSCopyAllRoleHandlersForContentType(CFSTR("public.plain-text"), kLSRolesEditor)) ?: @[];
}

static BOOL containsIdentifier(NSArray<NSString *> *handlers, NSString *identifier) {
    for (NSString *handler in handlers) {
        if ([handler caseInsensitiveCompare:identifier] == NSOrderedSame) return YES;
    }
    return NO;
}

static BOOL waitForRegistration(NSString *identifier, BOOL expected) {
    for (int attempt = 0; attempt < 100; ++attempt) {
        if (containsIdentifier(editorHandlers(), identifier) == expected) return YES;
        usleep(50000);
    }
    return NO;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        NSString *path = [NSString stringWithUTF8String:argv[1]];
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Contents/Info.plist"]];
        NSString *identifier = plist[@"CFBundleIdentifier"];
        // Refuse to unregister any non-fixture app, including on malformed input.
        if (![identifier hasPrefix:@"sh.blackboard.hutch-uti-test-"]) return 3;
        if (plist[@"UTImportedTypeDeclarations"] || plist[@"UTExportedTypeDeclarations"]) {
            fprintf(stderr, "Existing UTI reference unexpectedly declares a type\n");
            return 4;
        }
        if (containsIdentifier(editorHandlers(), identifier)) {
            fprintf(stderr, "Fixture identifier was already registered before the test\n");
            return 5;
        }
        // Register from a normal application location: temporary-directory
        // registration can report success without producing a discoverable app.
        NSFileManager *files = NSFileManager.defaultManager;
        NSString *applications = [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"];
        BOOL hadApplications = [files fileExistsAtPath:applications];
        NSError *installError = nil;
        if (![files createDirectoryAtPath:applications withIntermediateDirectories:YES attributes:nil error:&installError]) return 6;
        NSString *installed = [applications stringByAppendingPathComponent:[NSString stringWithFormat:@"Hutch UTI Fixture %@.app", NSUUID.UUID.UUIDString]];
        if (![files copyItemAtPath:path toPath:installed error:&installError]) {
            [files removeItemAtPath:installed error:nil];
            if (!hadApplications) rmdir(applications.fileSystemRepresentation);
            return 7;
        }
        path = installed;
        NSString *originalDefault = CFBridgingRelease(LSCopyDefaultRoleHandlerForContentType(CFSTR("public.plain-text"), kLSRolesEditor));
        NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
        int result = 1;
        @try {
            OSStatus status = LSRegisterURL((__bridge CFURLRef)url, true);
            if (status != noErr) {
                fprintf(stderr, "LSRegisterURL failed: %d\n", (int)status);
            } else if (!waitForRegistration(identifier, YES)) {
                NSArray *registered = CFBridgingRelease(LSCopyApplicationURLsForBundleIdentifier((__bridge CFStringRef)identifier, NULL));
                fprintf(stderr, "Generated app is absent from plain-text editor handlers (bundle registrations: %lu)\n", (unsigned long)registered.count);
            } else {
                NSString *currentDefault = CFBridgingRelease(LSCopyDefaultRoleHandlerForContentType(CFSTR("public.plain-text"), kLSRolesEditor));
                BOOL unchanged = originalDefault == currentDefault || [originalDefault isEqualToString:currentDefault];
                if (!unchanged) fprintf(stderr, "Registering an alternate editor changed the default handler\n");
                else result = 0;
            }
        } @finally {
            // LaunchServices exposes registration publicly; use its bundled tool to
            // unregister this exact temporary app. Never reset or rebuild the database.
            NSTask *cleanup = [[NSTask alloc] init];
            cleanup.executableURL = [NSURL fileURLWithPath:@"/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"];
            cleanup.arguments = @[@"-u", path];
            NSError *error = nil;
            if (![cleanup launchAndReturnError:&error]) {
                fprintf(stderr, "Could not unregister owned fixture: %s\n", error.localizedDescription.UTF8String);
                result = 1;
            } else {
                [cleanup waitUntilExit];
                if (cleanup.terminationStatus != 0 || !waitForRegistration(identifier, NO)) {
                    fprintf(stderr, "Owned fixture did not unregister cleanly\n");
                    result = 1;
                }
            }
            NSError *removeError = nil;
            if (![files removeItemAtPath:installed error:&removeError]) {
                fprintf(stderr, "Could not remove owned fixture: %s\n", removeError.localizedDescription.UTF8String);
                result = 1;
            }
            if (!hadApplications) rmdir(applications.fileSystemRepresentation);
        }
        if (result == 0) puts("Generated existing-UTI app registered as an editor; default unchanged; owned app unregistered");
        return result;
    }
}
