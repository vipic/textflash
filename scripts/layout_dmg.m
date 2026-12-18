// 在当前可写卷上生成 Finder 布局，不通过 Finder 打开任何窗口。
#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#import <libkern/OSByteOrder.h>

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
// AliasRecord v2：保留卷和文件 ID，却不能把构建机的挂载点、原始可写 DMG
// 或宿主机路径带到发布包。Finder 打开只读卷时应只需要卷内的图片。
static uint32_t catalogID(NSString *path) {
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    unsigned long long number = [attributes[NSFileSystemFileNumber] unsignedLongLongValue];
    if (!number || number >= UINT32_MAX) fail(@"无法取得卷内有效的 HFS+ 文件编号");
    return (uint32_t)number;
}
static NSData *portableAlias(NSData *source, NSString *volume, NSString *background) {
    const NSUInteger header = 150;
    const UInt8 *bytes = source.bytes;
    if (source.length < header || source.length != OSReadBigInt16(bytes, 4) ||
        OSReadBigInt16(bytes, 6) != 2) fail(@"不支持的背景 AliasRecord 格式");
    NSMutableData *result = [NSMutableData dataWithBytes:bytes length:header];
    // 系统生成的最小别名可能只含路径，父目录和文件编号均为 0xffffffff。
    uint32_t parentID = catalogID(background.stringByDeletingLastPathComponent);
    OSWriteBigInt32(result.mutableBytes, 46, parentID);
    OSWriteBigInt32(result.mutableBytes, 114, catalogID(background));
    BOOL foundPath = NO;
    for (NSUInteger offset = header; offset + 4 <= source.length;) {
        UInt16 tag = OSReadBigInt16(bytes, offset), size = OSReadBigInt16(bytes, offset + 2);
        offset += 4;
        NSUInteger padded = size + (size & 1);
        if (offset + padded > source.length) fail(@"背景引用字段越界");
        NSData *value = [NSData dataWithBytes:bytes + offset length:size];
        offset += padded;
        if (tag == 1 || tag == 20 || tag == 21) continue; // 重建目录链，丢弃宿主镜像及挂载标志
        if (tag == 2) {
            word(result, (1U << 16) | 4); // CNID 路径：根目录下仅有一级 .background
            word(result, parentID);
            value = [[NSString stringWithFormat:@"%@:.background:%Cbackground.png", volume, (unichar)0]
                     dataUsingEncoding:NSUTF8StringEncoding];
        } else if (tag == 19) {
            value = [[@"/Volumes" stringByAppendingPathComponent:volume] dataUsingEncoding:NSUTF8StringEncoding];
        } else if (tag == 18) {
            foundPath = [value isEqualToData:[@"/.background/background.png" dataUsingEncoding:NSUTF8StringEncoding]];
        }
        if (value.length > UINT16_MAX) fail(@"背景引用字段过长");
        word(result, ((uint32_t)tag << 16) | (uint32_t)value.length);
        [result appendData:value];
        if (value.length & 1) [result increaseLengthBy:1];
        if (tag == 0xffff && !size && foundPath && offset == source.length && result.length <= UINT16_MAX) {
            OSWriteBigInt16(result.mutableBytes, 4, (uint16_t)result.length);
            return result;
        }
    }
    fail(@"背景引用缺少卷内路径或结束标记");
    return nil;
}

int main(int argc, const char *argv[]) { @autoreleasepool {
    if (argc != 3) fail(@"需要挂载点和应用名");
    NSString *root = @(argv[1]), *app = [@(argv[2]) stringByAppendingString:@".app"];
    NSString *background = [root stringByAppendingPathComponent:@".background/background.png"];
    // icvp 的 backgroundImageAlias 是 Carbon AliasRecord，不是路径或 Foundation bookmark。
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    AliasHandle handle = NULL;
    OSStatus status = FSNewAliasFromPath(NULL, background.fileSystemRepresentation, 0, &handle, NULL);
    if (status != noErr || !handle) fail([NSString stringWithFormat:@"无法引用卷内背景图（%d）", (int)status]);
    NSData *source = [NSData dataWithBytes:*handle length:GetAliasSize(handle)];
    DisposeHandle((Handle)handle);
    NSData *alias = portableAlias(source, @(argv[2]), background);
    // 在非标准挂载目录校验可移植引用，拒绝误命中另一份同名卷。
    AliasHandle test = NULL;
    FSRef resolved, expected;
    Boolean changed = false;
    if (PtrToHand(alias.bytes, (Handle *)&test, (Size)alias.length) != noErr ||
        FSPathMakeRef((const UInt8 *)background.fileSystemRepresentation, &expected, NULL) != noErr ||
        FSResolveAliasWithMountFlags(NULL, test, &resolved, &changed, kResolveAliasFileNoUI) != noErr ||
        FSCompareFSRefs(&expected, &resolved) != noErr) fail(@"背景引用无法定位到当前安装卷内的图片");
    DisposeHandle((Handle)test);
#pragma clang diagnostic pop

    // 根目录视图和两个图标足以装入一个 DSDB 叶页；记录按文件名、属性码排序。
    const unsigned count = 7;
    NSMutableData *leaf = [NSMutableData data]; word(leaf, 0); word(leaf, count);
    record(leaf, @".", "bwsp", "blob", blob(@{@"WindowBounds":@"{{200, 200}, {540, 350}}", @"ShowSidebar":@NO, @"ShowToolbar":@NO, @"ShowStatusBar":@NO, @"ShowTabView":@NO, @"ContainerShowSidebar":@NO}));
    NSData *iconView = [@"icnv" dataUsingEncoding:NSASCIIStringEncoding];
    record(leaf, @".", "icvl", "type", iconView);
    record(leaf, @".", "icvp", "blob", blob(@{
        @"viewOptionsVersion":@1, @"backgroundType":@2, @"backgroundImageAlias":alias,
        @"backgroundColorRed":@1.0, @"backgroundColorGreen":@1.0, @"backgroundColorBlue":@1.0,
        @"scrollPositionX":@0.0, @"scrollPositionY":@0.0,
        @"iconSize":@120.0, @"textSize":@13.0, @"arrangeBy":@"none", @"labelOnBottom":@YES,
        @"showIconPreview":@YES, @"showItemInfo":@NO, @"gridSpacing":@100.0,
        @"gridOffsetX":@0.0, @"gridOffsetY":@0.0
    }));
    NSMutableData *version = [NSMutableData data]; word(version, 1);
    record(leaf, @".", "vSrn", "long", version);
    record(leaf, @".", "vstl", "type", iconView);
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
