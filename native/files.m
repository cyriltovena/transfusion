#import <Foundation/Foundation.h>
#import <sys/stat.h>

static NSString *canonical(NSString *path) {
    char resolved[PATH_MAX];
    if (!path || !realpath(path.fileSystemRepresentation, resolved)) return nil;
    return [NSString stringWithUTF8String:resolved];
}

static NSDictionary *dictionary(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static NSString *filePath(const uint8_t *p, size_t n) {
    if (!n || n >= PATH_MAX || memchr(p, 0, n)) return nil;
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding];
}

uint64_t tf_realpath(const uint8_t *p, size_t n, uint8_t *out, size_t cap) {
    NSData *data = [canonical(filePath(p, n)) dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length > cap) return 0;
    [data getBytes:out length:data.length];
    return data.length;
}

// Distinguish missing pins from dangling links or inaccessible files.
uint64_t tf_path_kind(const uint8_t *p, size_t n) {
    NSString *path = filePath(p, n);
    if (!path) return 3;
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st)) return errno == ENOENT ? 0 : 3;
    if (S_ISLNK(st.st_mode)) return 1;
    return S_ISREG(st.st_mode) && [NSFileManager.defaultManager isExecutableFileAtPath:path] ? 2 : 3;
}

static NSDictionary *bundleIdentity(NSDictionary *info) {
    return @{@"identifier": info[@"CFBundleIdentifier"] ?: NSNull.null,
        @"version": info[@"CFBundleShortVersionString"] ?: NSNull.null,
        @"executable": info[@"CFBundleExecutable"] ?: NSNull.null};
}

uint64_t tf_metadata(const uint8_t *p, size_t n, bool plist, uint8_t *out, size_t cap) {
    NSString *path = filePath(p, n);
    struct stat st;
    if (!path || lstat(path.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode) ||
        st.st_size <= 0 || st.st_size > 2097152) return 0;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (plist) {
        // NSBundle caches metadata across cask replacement. Read the file.
        NSDictionary *info = data ? dictionary([NSPropertyListSerialization propertyListWithData:data
            options:0 format:nil error:nil]) : nil;
        NSDictionary *fields = bundleIdentity(info);
        if (![NSJSONSerialization isValidJSONObject:fields]) return 0;
        data = [NSJSONSerialization dataWithJSONObject:fields options:0 error:nil];
    }
    if (data.length <= cap) [data getBytes:out length:data.length];
    return data.length;
}
