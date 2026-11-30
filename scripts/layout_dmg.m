// 在当前可写卷上生成 Finder 布局，不通过 Finder 打开任何窗口。
#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>

static void fail(NSString *message) {
    fprintf(stderr, "DMG 布局失败：%s\n", message.UTF8String);
    exit(1);
}
static void word(NSMutableData *data, uint32_t value) {
    uint32_t big = CFSwapInt32HostToBig(value);
    [data appendBytes:&big length:4];
}
static void code(NSMutableData *data, const char *value) { [data appendBytes:value length:4]; }
static NSData *blob(NSDictionary *settings) {
    NSError *error = nil;
    NSData *plist = [NSPropertyListSerialization dataWithPropertyList:settings format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
    if (!plist) fail([NSString stringWithFormat:@"无法编码视图设置（%ld）", (long)error.code]);
    return plist;
}
static NSData *position(uint32_t x, uint32_t y) {
    NSMutableData *data = [NSMutableData data];
    word(data, x); word(data, y); word(data, 0xffffffff); word(data, 0xffff0000);
    return data;
}
static void record(NSMutableData *leaf, NSString *name, const char *key, const char *type, NSData *data) {
    word(leaf, (uint32_t)name.length);
    [leaf appendData:[name dataUsingEncoding:NSUTF16BigEndianStringEncoding]];
    code(leaf, key); code(leaf, type);
    if (!strcmp(type, "blob")) word(leaf, (uint32_t)data.length);
    [leaf appendData:data];
}
static void put(NSMutableData *store, NSUInteger offset, NSData *bytes) {
    [store replaceBytesInRange:NSMakeRange(offset, bytes.length) withBytes:bytes.bytes];
}
int main(int argc, const char *argv[]) { @autoreleasepool {
    if (argc != 3) fail(@"需要挂载点和应用名");
    NSString *root = @(argv[1]), *app = [@(argv[2]) stringByAppendingString:@".app"];
    NSString *background = [root stringByAppendingPathComponent:@".background/background.png"];
    // icvp 的 backgroundImageAlias 是 Carbon AliasRecord，不是路径或 Foundation bookmark。
    AliasHandle handle = NULL;
    OSStatus status = FSNewAliasFromPath(NULL, background.fileSystemRepresentation, 0, &handle, NULL);
    if (status != noErr || !handle) fail([NSString stringWithFormat:@"无法引用卷内背景图（%d）", (int)status]);
    NSData *alias = [NSData dataWithBytes:*handle length:GetAliasSize(handle)];
    DisposeHandle((Handle)handle);

    // 根目录视图和两个图标足以装入一个 DSDB 叶页；记录按文件名、属性码排序。
    const unsigned count = 6;
    NSMutableData *leaf = [NSMutableData data]; word(leaf, 0); word(leaf, count);
    record(leaf, @".", "bwsp", "blob", blob(@{@"WindowBounds":@"{{200, 200}, {540, 350}}", @"ShowSidebar":@NO, @"ShowToolbar":@NO, @"ShowStatusBar":@NO, @"ShowTabView":@NO, @"ContainerShowSidebar":@NO}));
    record(leaf, @".", "icvp", "blob", blob(@{@"viewOptionsVersion":@1, @"backgroundType":@2, @"backgroundImageAlias":alias, @"iconSize":@120.0, @"textSize":@13.0, @"arrangeBy":@"none", @"labelOnBottom":@YES, @"showIconPreview":@YES, @"showItemInfo":@NO, @"gridSpacing":@100.0, @"gridOffsetX":@0.0, @"gridOffsetY":@0.0}));
    NSMutableData *version = [NSMutableData data]; word(version, 1);
    record(leaf, @".", "vSrn", "long", version);
    record(leaf, @".", "vstl", "type", [@"icnv" dataUsingEncoding:NSASCIIStringEncoding]);
    record(leaf, @"Applications", "Iloc", "blob", position(401, 167));
    record(leaf, app, "Iloc", "blob", position(140, 167));
    if (leaf.length > 4096) fail(@"布局超过单页容量");

    // Bud1 地址相对文件第 4 字节，低 5 位编码块大小的 log2。
    NSMutableData *header = [NSMutableData data]; word(header, 1); code(header, "Bud1");
    word(header, 8192); word(header, 2048); word(header, 8192); word(header, 0x100c);
    NSMutableData *tree = [NSMutableData data];
    word(tree, 2); word(tree, 0); word(tree, count); word(tree, 1); word(tree, 4096);
    NSMutableData *allocator = [NSMutableData data]; word(allocator, 3); word(allocator, 0);
    word(allocator, 8192 + 11); word(allocator, 64 + 5); word(allocator, 4096 + 12);
    [allocator increaseLengthBy:(256 - 3) * 4]; word(allocator, 1);
    [allocator appendBytes:"\x04" length:1]; code(allocator, "DSDB"); word(allocator, 1);
    for (unsigned power = 0; power < 32; power++) {
        switch (power) {
            case 5: word(allocator, 2); word(allocator, 32); word(allocator, 96); break;
            case 11: word(allocator, 2); word(allocator, 2048); word(allocator, 10240); break;
            case 12: word(allocator, 1); word(allocator, 12288); break;
            default:
                if ((power >= 7 && power <= 10) || (power >= 14 && power <= 30)) {
                    word(allocator, 1); word(allocator, 1u << power);
                } else word(allocator, 0);
        }
    }
    NSMutableData *store = [NSMutableData dataWithLength:4 + 8192 + 2048];
    put(store, 0, header); put(store, 4 + 64, tree); put(store, 4 + 4096, leaf); put(store, 4 + 8192, allocator);
    NSError *error = nil;
    if (![store writeToFile:[root stringByAppendingPathComponent:@".DS_Store"] options:NSDataWritingAtomic error:&error])
        fail([NSString stringWithFormat:@"布局写入失败（%ld）", (long)error.code]);
    return 0;
} }
