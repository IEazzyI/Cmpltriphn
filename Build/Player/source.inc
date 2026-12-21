// The phone supplies one MSL file per Vulkan function. Keep the Classic
// renderer's binding model. No desktop metallib or modern NVN shader cache.
static id<MTLLibrary> nx_classic_library(NSString *symbol) {
    if (g_lib) return g_lib;
    const char *root = getenv("DM_MSL_DIR");
    if (!root || ![symbol hasPrefix:@"vk_"] || symbol.length < 19) return nil;
    NSString *key = [symbol substringFromIndex:3];
    if ([key rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:
            @"0123456789abcdef_vp"] invertedSet]].location != NSNotFound) return nil;
    static NSCache *cache;
    static dispatch_once_t initCache;
    dispatch_once(&initCache, ^{ cache = [NSCache new]; cache.countLimit = 48; });
    id<MTLLibrary> found = [cache objectForKey:key];
    if (found) return found;
    NSString *path = [NSString stringWithFormat:@"%s/vk/msl/%@.metal", root, key];
    NSError *err = nil;
    NSString *source = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&err];
    MTLCompileOptions *opt = [MTLCompileOptions new];
    opt.languageVersion = MTLLanguageVersion2_4;
    opt.preserveInvariance = YES;
    id<MTLLibrary> lib = source ? [g_dev newLibraryWithSource:source options:opt error:&err] : nil;
    if (lib) [cache setObject:lib forKey:key];
    else LOG("[Classic] shader %s: %s", key.UTF8String, err.localizedDescription.UTF8String);
    return lib;
}
static id<MTLFunction> nx_function(NSString *name) {
    return [nx_classic_library(name) newFunctionWithName:name];
}
