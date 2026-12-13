//
//  LSStoreParser.m
//  Qingsao
//
//  CSStore2 ("bdsl") parser ported from WQFiles by kolbicz
//  (GPL-3.0-or-later): record layouts, string-table decoding, container
//  claiming, AppGroup path extraction and the unknown-layout vote /
//  worked-out-layout fallback follow the original. Unlike WQFiles, which
//  uses a worked-out layout only for names and the path list, Qingsao
//  uses its container -> bundle id map for identity (flagged via
//  @"autoLayout" so callers can rank it below prefs heuristics), because
//  naming unknown containers is the point here.
//

#import "LSStoreParser.h"
#include <stdlib.h>
#include <string.h>

static const size_t kLSMinStoreBytes = 0x1000;
static const size_t kLSMaxStoreBytes = 64u * 1024u * 1024u;
static const uint32_t kLSMaxStringID = 0x01000000u;
static const NSUInteger kLSMaxBundleRecords = 100000;
static const NSUInteger kLSMaxDecodedStrings = 200000;
static const NSUInteger kLSMaxDecodedStringBytes = 8u * 1024u * 1024u;
static const size_t kLSMaxRecordSize = 0x25c;

// Record layouts by release. Offsets are from the record body (after the
// 8-byte header).
typedef struct {
    const char *label;
    uint32_t bundleSize, bundleID, container, name, displayName, bundlePath;
    uint32_t pluginSize, pluginBundleID, pluginContainer;
} LSLayout;

static const LSLayout kLSLayouts[] = {
    { "27.0", 0x250, 0x0c, 0x68, 0x6c, 0x74, 0x00, 0x118, 0x00, 0x54 },
    { "26",   0x23c, 0x0c, 0x64, 0x68, 0x70, 0x00, 0x104, 0x00, 0x50 },
    // iOS 26.5: same record sizes, container fields 4 bytes earlier.
    { "26.5",  0x23c, 0x0c, 0x60, 0x64, 0x6c, 0x00, 0x104, 0x00, 0x4c },
    { "26.5b", 0x23c, 0x08, 0x60, 0x64, 0x6c, 0x00, 0x104, 0x00, 0x4c },
    // iOS 27.2: container fields 4 bytes later than on 27.0; whether the
    // bundle id moved too is unknown, so both positions are tried and the
    // layout that maps the most containers wins.
    { "27.2",  0x25c, 0x0c, 0x6c, 0x70, 0x78, 0x00, 0x120, 0x00, 0x58 },
    { "27.2b", 0x25c, 0x10, 0x6c, 0x70, 0x78, 0x00, 0x120, 0x04, 0x58 },
    { "27.2c", 0x25c, 0x0c, 0x6c, 0x70, 0x78, 0x00, 0x120, 0x04, 0x58 },
    { "27.2d", 0x25c, 0x10, 0x6c, 0x70, 0x78, 0x00, 0x120, 0x00, 0x58 },
    // iOS 27.3 beta: app records as on 27.2, plugin records changed.
    // Confirmed on a device (24C5037i): "27.3d", 0xf0-byte plugin records
    // with bundle id at +0x04 and container at +0x6c. The other three
    // candidates from the layout hint stay as fallbacks. On 27.3 RC
    // (24C65) none of the known layouts mapped more than a handful of
    // containers, so the worked-out-layout fallback below carries it.
    { "27.3",  0x25c, 0x0c, 0x6c, 0x70, 0x78, 0x00, 0x134, 0x00, 0x58 },
    { "27.3b", 0x25c, 0x0c, 0x6c, 0x70, 0x78, 0x00, 0x134, 0x04, 0x58 },
    { "27.3c", 0x25c, 0x0c, 0x6c, 0x70, 0x78, 0x00, 0x0f0, 0x00, 0x6c },
    { "27.3d", 0x25c, 0x0c, 0x6c, 0x70, 0x78, 0x00, 0x0f0, 0x04, 0x6c },
};
static const size_t kLSLayoutCount = sizeof(kLSLayouts) / sizeof(kLSLayouts[0]);

static uint32_t ls_rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }

static NSString *ls_cs_string(const uint8_t *b, size_t n, size_t o)
{
    if (o > n || n - o < 8) return nil;
    uint32_t len = ls_rd32(b + o + 4);
    // Strings are padded with zero bytes to a multiple of 4. One whose
    // length is already a multiple of 4 has no terminator (container paths
    // are 84 or 88 bytes), so only shorter ones must end in a zero byte.
    if (len == 0 || len >= 0x800 || len >= n - o - 8 || (len % 4 && b[o + 8 + len] != 0)) return nil;
    if (memchr(b + o + 8, 0, len)) return nil;
    return [[NSString alloc] initWithBytes:b + o + 8 length:len encoding:NSUTF8StringEncoding];
}

static BOOL ls_looks_like_bundle_id(NSString *s)
{
    static NSCharacterSet *bad;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bad = [[NSCharacterSet characterSetWithCharactersInString:
                @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"] invertedSet];
    });
    return s.length > 2 && [s containsString:@"."] && ![s hasPrefix:@"."]
        && [s rangeOfCharacterFromSet:bad].location == NSNotFound;
}

static BOOL ls_is_name_format_scalar(uint32_t c)
{
    return c == 0x00ad || (c >= 0x0600 && c <= 0x0605) || c == 0x061c || c == 0x06dd ||
        c == 0x070f || (c >= 0x0890 && c <= 0x0891) || c == 0x08e2 || c == 0x180e ||
        (c >= 0x200b && c <= 0x200f) || (c >= 0x202a && c <= 0x202e) ||
        (c >= 0x2060 && c <= 0x206f) || c == 0xfeff;
}

static NSString *ls_safe_name(NSString *value)
{
    if (!value.length) return nil;
    NSMutableString *safe = [NSMutableString stringWithCapacity:value.length];
    for (NSUInteger i = 0; i < value.length;) {
        uint32_t scalar = [value characterAtIndex:i++];
        if (scalar >= 0xd800 && scalar <= 0xdbff) {
            if (i >= value.length) return nil;
            unichar low = [value characterAtIndex:i++];
            if (low < 0xdc00 || low > 0xdfff) return nil;
            scalar = 0x10000u + ((scalar - 0xd800u) << 10) + (low - 0xdc00u);
        } else if (scalar >= 0xdc00 && scalar <= 0xdfff) {
            return nil;
        }
        if (ls_is_name_format_scalar(scalar) || scalar == 0x2028 || scalar == 0x2029) {
            [safe appendString:@"\uFFFD"];
        } else if (scalar <= 0xffff) {
            [safe appendFormat:@"%C", (unichar)scalar];
        } else {
            scalar -= 0x10000u;
            [safe appendFormat:@"%C%C", (unichar)(0xd800u + (scalar >> 10)),
             (unichar)(0xdc00u + (scalar & 0x3ffu))];
        }
    }
    NSString *normalized = [safe precomposedStringWithCanonicalMapping];
    normalized = [normalized stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!normalized.length || [normalized hasPrefix:@"/"] || [normalized containsString:@".app/"]) return nil;
    if ([normalized rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
    return normalized;
}

static BOOL ls_is_data_container_path(NSString *path)
{
    static NSArray<NSString *> *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[@"/private/var/mobile/Containers/Data/Application/",
                     @"/private/var/mobile/Containers/Data/PluginKitPlugin/"];
    });
    for (NSString *prefix in prefixes) {
        if (![path hasPrefix:prefix] || path.length != prefix.length + 36) continue;
        return [[NSUUID alloc] initWithUUIDString:[path substringFromIndex:prefix.length]] != nil;
    }
    return NO;
}

// MARK: Unknown-layout fallback (worked out from the store)
//
// When no known layout maps at least half of the container folders in
// the store (a new iOS release moved the record layout), the records
// that point at container paths are found from layout votes: every
// string reference to a data-container path votes for the (record size,
// container offset) pairs that could hold it. For each top candidate
// type the bundle-id offset is searched, scored by distinct ids so a
// repeating type field never wins. The result must map at least half
// of the container path references, with near-distinct ids and few
// conflicts, or it is not used at all.

static NSString *ls_clean_path(NSString *path)
{
    if ([path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
    if ([path hasPrefix:@"/var/"]) path = [@"/private" stringByAppendingString:path];
    return path;
}

static int ls_u32_cmp(const void *a, const void *b)
{
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : x > y;
}

// String refs (id << 2) of the data container paths stored in the
// database, sorted; independent of the record layout.
static NSMutableData *ls_container_path_refs(const uint8_t *b, size_t n)
{
    NSMutableData *refData = [NSMutableData new];
    static const char needle[] = "/var/mobile/Containers/Data/";
    const size_t needleLen = sizeof(needle) - 1;
    const uint8_t *cursor = b, *end = b + n;
    while (cursor < end) {
        const uint8_t *hit = memmem(cursor, (size_t)(end - cursor), needle, needleLen);
        if (!hit) break;
        cursor = hit + needleLen;
        const uint8_t *start = hit;
        if ((size_t)(hit - b) >= 8 && memcmp(hit - 8, "/private", 8) == 0) start = hit - 8;
        size_t o = (size_t)(start - b);
        if (o < 8 || o % 4) continue;
        uint32_t len = ls_rd32(start - 4);
        if (len < needleLen || len > 0x100 || len > (size_t)(end - start)) continue;
        uint32_t ref = ls_rd32(start - 8) << 2;
        if (ref) [refData appendBytes:&ref length:sizeof(ref)];
        if (refData.length / sizeof(uint32_t) >= 20000) break;
    }
    NSUInteger count = refData.length / sizeof(uint32_t);
    if (count) qsort(refData.mutableBytes, count, sizeof(uint32_t), ls_u32_cmp);
    return refData;
}

// The distinct data container folders the store names, read from the
// path strings themselves (independent of any layout).
static NSSet<NSString *> *ls_container_folders(const uint8_t *b, size_t n)
{
    NSMutableSet<NSString *> *folders = [NSMutableSet set];
    static const char needle[] = "/var/mobile/Containers/Data/";
    const size_t needleLen = sizeof(needle) - 1;
    const uint8_t *cursor = b, *end = b + n;
    while (cursor < end && folders.count < 20000) {
        const uint8_t *hit = memmem(cursor, (size_t)(end - cursor), needle, needleLen);
        if (!hit) break;
        cursor = hit + needleLen;
        const uint8_t *start = hit;
        if ((size_t)(hit - b) >= 8 && memcmp(hit - 8, "/private", 8) == 0) start = hit - 8;
        size_t o = (size_t)(start - b);
        if (o < 8 || o % 4) continue;
        NSString *path = ls_clean_path(ls_cs_string(b, n, o - 8));
        if (path && ls_is_data_container_path(path)) [folders addObject:path];
    }
    return folders;
}

// The vote is diagnostics-grade work: it must stay cheap whatever the
// store holds (a malformed one can repeat path references everywhere).
static const NSUInteger kLSMaxVoteMatches = 32768;
static const NSUInteger kLSMaxVoteSteps = 1u << 23;
static const NSUInteger kLSMaxVoteKeys = 1u << 16;

// Votes for (record size, offset of the container reference).
static NSCountedSet<NSNumber *> *ls_layout_votes(const uint8_t *b, size_t n,
                                                 const uint32_t *refs, NSUInteger pathCount,
                                                 BOOL *cutOff)
{
    NSCountedSet<NSNumber *> *votes = [NSCountedSet new];
    NSUInteger matches = 0, steps = 0;
    *cutOff = NO;
    for (size_t q = 0; q + 4 <= n && !*cutOff; q += 4) {
        uint32_t v = ls_rd32(b + q);
        if (!v || (v & 3) || !bsearch(&v, refs, pathCount, sizeof(uint32_t), ls_u32_cmp)) continue;
        if (++matches > kLSMaxVoteMatches) { *cutOff = YES; break; }
        for (size_t k = 0; k < 0x400 && q >= 8 + k; k += 4) {
            if (++steps > kLSMaxVoteSteps) { *cutOff = YES; break; }
            uint32_t size = ls_rd32(b + q - 8 - k + 4);
            if (size >= 0x40 && size <= 0x800 && size % 4 == 0 && k < size) {
                NSNumber *key = @((uint64_t)size << 16 | k);
                if (votes.count >= kLSMaxVoteKeys && ![votes containsObject:key]) continue;
                [votes addObject:key];
            }
        }
    }
    return votes;
}

// Records of the given types ((size << 16) | container offset) that
// point at a container path, collected in one pass, plus the strings
// those records refer to (an id with two different paths is unusable).
static NSArray<NSData *> *ls_auto_collect(const uint8_t *b, size_t n, size_t heap,
                                          const uint32_t *refs, NSUInteger pathCount,
                                          NSArray<NSNumber *> *keys,
                                          NSMutableDictionary<NSNumber *, NSString *> *strings,
                                          NSMutableDictionary<NSNumber *, id> *paths)
{
    enum { kMaxTypes = 16 };
    NSUInteger count = MIN(keys.count, (NSUInteger)kMaxTypes);
    uint32_t sizes[kMaxTypes], coffs[kMaxTypes];
    NSMutableArray<NSMutableData *> *records = [NSMutableArray new];
    for (NSUInteger c = 0; c < count; c++) {
        sizes[c] = (uint32_t)(keys[c].unsignedLongLongValue >> 16);
        coffs[c] = (uint32_t)(keys[c].unsignedLongLongValue & 0xffff);
        [records addObject:[NSMutableData new]];
    }
    const uint32_t kIDs = kLSMaxStringID;
    uint8_t *need = calloc(kIDs / 8, 1);
    if (!need) return @[];
    NSUInteger total = 0;
    for (size_t o = 0; o + 8 <= n && total < 200000; o += 4) {
        uint32_t size = ls_rd32(b + o + 4);
        for (NSUInteger c = 0; c < count; c++) {
            if (size != sizes[c] || o + 8 + size > n || coffs[c] + 4 > size) continue;
            uint32_t ref = ls_rd32(b + o + 8 + coffs[c]);
            if (!ref || (ref & 3) || !bsearch(&ref, refs, pathCount, sizeof(uint32_t), ls_u32_cmp)) continue;
            uint32_t at = (uint32_t)(o + 8);
            [records[c] appendBytes:&at length:sizeof(at)];
            total++;
            for (uint32_t k = 0; k + 4 <= size; k += 4) {
                uint32_t r = ls_rd32(b + o + 8 + k);
                if (r && !(r & 3) && (r >> 2) < kIDs) need[(r >> 2) / 8] |= 1 << ((r >> 2) % 8);
            }
        }
    }
    for (size_t o = 0; o + 8 <= n && strings.count < kLSMaxDecodedStrings; o += 4) {
        uint32_t sid = ls_rd32(b + o);
        if (!sid || sid >= kIDs || !(need[sid / 8] & (1 << (sid % 8)))) continue;
        uint32_t len = ls_rd32(b + o + 4);
        if (!len || len >= 0x800) continue;
        BOOL pathShaped = o + 8 < n && b[o + 8] == '/';
        if (!pathShaped && strings[@(sid)] && o < heap) continue;
        NSString *str = ls_cs_string(b, n, o);
        if (!str) continue;
        if (pathShaped) {
            if ([str containsString:@"/mobile/Containers/Data/"]) {
                id previous = paths[@(sid)];
                if (!previous) paths[@(sid)] = str;
                else if (![previous isEqual:str]) paths[@(sid)] = NSNull.null;
            }
            continue;
        }
        if (!strings[@(sid)] || o >= heap) strings[@(sid)] = str;
    }
    free(need);
    return records;
}

// Works out an unknown layout. On success *containersOut is the
// container path -> bundle id map and *description describes the
// record types for the log. Returns NO when nothing plausible maps at
// least half of the container path references.
static BOOL ls_auto_layout(const uint8_t *b, size_t n, size_t heap, NSData *pathRefs,
                           NSDictionary **containersOut, NSString **description)
{
    const uint32_t *refs = pathRefs.bytes;
    NSUInteger pathCount = pathRefs.length / sizeof(uint32_t);
    if (pathCount < 20) return NO;
    NSUInteger minVotes = MAX((NSUInteger)10, pathCount / 50);

    BOOL cutOff = NO;
    NSCountedSet<NSNumber *> *votes = ls_layout_votes(b, n, refs, pathCount, &cutOff);
    NSArray<NSNumber *> *ranked = [[votes.allObjects filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(NSNumber *key, NSDictionary *__unused bindings) {
            return [votes countForObject:key] >= minVotes;
        }]] sortedArrayUsingComparator:^NSComparisonResult(NSNumber *x, NSNumber *y) {
            NSUInteger cx = [votes countForObject:x], cy = [votes countForObject:y];
            return cx > cy ? NSOrderedAscending : cx < cy ? NSOrderedDescending : [x compare:y];
        }];
    if (ranked.count > 10) ranked = [ranked subarrayWithRange:NSMakeRange(0, 10)];
    if (!ranked.count) return NO;

    NSMutableDictionary<NSNumber *, NSString *> *strings = [NSMutableDictionary new];
    NSMutableDictionary<NSNumber *, id> *paths = [NSMutableDictionary new];
    NSArray<NSData *> *candidateRecords = ls_auto_collect(b, n, heap, refs, pathCount,
                                                          ranked, strings, paths);
    if (candidateRecords.count != ranked.count) return NO;
    NSString *(^pathFor)(uint32_t) = ^NSString *(uint32_t ref) {
        id path = paths[@(ref >> 2)];
        if (![path isKindOfClass:NSString.class]) return nil;
        NSString *clean = ls_clean_path(path);
        return ls_is_data_container_path(clean) ? clean : nil;
    };
    // Container -> bundle id for one record type and bundle id offset.
    NSMutableDictionary *(^mapFor)(NSUInteger, uint32_t, uint32_t) =
        ^NSMutableDictionary *(NSUInteger c, uint32_t coff, uint32_t boff) {
            const uint32_t *at = candidateRecords[c].bytes;
            NSUInteger count = candidateRecords[c].length / sizeof(uint32_t);
            NSMutableDictionary<NSString *, id> *map = [NSMutableDictionary new];
            for (NSUInteger i = 0; i < count; i++) {
                uint32_t bref = ls_rd32(b + at[i] + boff), cref = ls_rd32(b + at[i] + coff);
                if (!bref || (bref & 3)) continue;
                NSString *bid = strings[@(bref >> 2)], *path = pathFor(cref);
                if (!path || !ls_looks_like_bundle_id(bid)) continue;
                id known = map[path];
                if (!known) map[path] = bid;
                else if (![known isEqual:bid]) map[path] = NSNull.null;
            }
            for (NSString *path in map.allKeys)
                if (map[path] == NSNull.null) [map removeObjectForKey:path];
            return map;
        };

    // Per type: search the bundle id offset.
    NSMutableArray<NSDictionary *> *results = [NSMutableArray new];
    for (NSUInteger c = 0; c < ranked.count; c++) {
        uint32_t size = (uint32_t)(ranked[c].unsignedLongLongValue >> 16);
        uint32_t coff = (uint32_t)(ranked[c].unsignedLongLongValue & 0xffff);
        NSDictionary *best = nil;
        for (uint32_t boff = 0; boff + 4 <= size; boff += 4) {
            if (boff == coff) continue;
            NSMutableDictionary *map = mapFor(c, coff, boff);
            // A real bundle id field holds a different id for nearly
            // every container; a type or class field repeats.
            NSUInteger distinct = [NSSet setWithArray:map.allValues].count;
            if (distinct * 10 < map.count * 9) continue;
            if (distinct > [best[@"distinct"] unsignedIntegerValue])
                best = @{ @"map": map, @"distinct": @(distinct), @"size": @(size),
                          @"container": @(coff), @"bundle": @(boff) };
        }
        if (best && [best[@"map"] count] >= minVotes) [results addObject:best];
    }
    [results sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        NSUInteger cx = [x[@"map"] count], cy = [y[@"map"] count];
        return cx > cy ? NSOrderedAscending : cx < cy ? NSOrderedDescending : NSOrderedSame;
    }];
    if (!results.count) return NO;

    // Plausibility: the best one or two types together must map at
    // least half of the container path references without conflicts.
    NSMutableDictionary<NSString *, id> *containers = [results[0][@"map"] mutableCopy];
    NSMutableArray<NSDictionary *> *used = [NSMutableArray arrayWithObject:results[0]];
    for (NSUInteger r = 1; r < results.count && used.count < 2; r++) {
        NSDictionary *other = results[r];
        if ([other[@"size"] isEqual:results[0][@"size"]]) continue;
        NSUInteger added = 0, conflicts = 0;
        NSDictionary *map = other[@"map"];
        for (NSString *path in map) {
            id known = containers[path];
            if (!known) added++;
            else if (![known isEqual:map[path]]) conflicts++;
        }
        if (conflicts * 20 > map.count || added < minVotes) continue;
        for (NSString *path in map) {
            id known = containers[path];
            if (!known) containers[path] = map[path];
            else if (![known isEqual:map[path]]) containers[path] = NSNull.null;
        }
        [used addObject:other];
    }
    for (NSString *path in containers.allKeys)
        if (containers[path] == NSNull.null) [containers removeObjectForKey:path];
    // No half-of-all-paths gate here: on iOS 27.3 RC the known layout
    // already maps the plug-in containers, so the worked-out layout
    // only has to recover the app containers. The caller gates on how
    // many app containers this map actually adds.

    NSMutableArray<NSString *> *parts = [NSMutableArray new];
    for (NSDictionary *result in used)
        [parts addObject:[NSString stringWithFormat:@"0x%x-byte records (container +0x%x, bundle id +0x%x): %lu",
                          [result[@"size"] unsignedIntValue],
                          [result[@"container"] unsignedIntValue],
                          [result[@"bundle"] unsignedIntValue],
                          (unsigned long)[result[@"map"] count]]];
    if (containersOut) *containersOut = [containers copy];
    if (description) *description = [NSString stringWithFormat:@"%@; %lu of %lu container paths",
                                     [parts componentsJoinedByString:@" + "],
                                     (unsigned long)containers.count, (unsigned long)pathCount];
    return YES;
}

// Top layout votes as "0xSIZE@0xOFFSET xCOUNT", for the log when even
// the worked-out layout fails, so a pasted log shows where it moved.
static NSString *ls_layout_hint(const uint8_t *b, size_t n, NSData *pathRefs)
{
    const uint32_t *refs = pathRefs.bytes;
    NSUInteger pathCount = pathRefs.length / sizeof(uint32_t);
    if (!pathCount) return @"no container paths in store";
    BOOL cutOff = NO;
    NSCountedSet<NSNumber *> *votes = ls_layout_votes(b, n, refs, pathCount, &cutOff);
    NSArray<NSNumber *> *top = [votes.allObjects sortedArrayUsingComparator:
        ^NSComparisonResult(NSNumber *x, NSNumber *y) {
            NSUInteger cx = [votes countForObject:x], cy = [votes countForObject:y];
            return cx > cy ? NSOrderedAscending : cx < cy ? NSOrderedDescending : [x compare:y];
        }];
    NSMutableArray<NSString *> *parts = [NSMutableArray new], *large = [NSMutableArray new];
    for (NSNumber *key in top) {
        uint64_t value = key.unsignedLongLongValue;
        NSString *text = [NSString stringWithFormat:@"0x%llx@0x%llx x%lu", value >> 16,
                          value & 0xffff, (unsigned long)[votes countForObject:key]];
        if (parts.count < 8) [parts addObject:text];
        if ((value >> 16) >= 0xe0 && large.count < 8) [large addObject:text];
        if (parts.count >= 8 && large.count >= 8) break;
    }
    return [NSString stringWithFormat:@"layout hint (record size@container offset): %@; large: %@%@",
            [parts componentsJoinedByString:@", "], [large componentsJoinedByString:@", "],
            cutOff ? @" (vote cut off at work limit)" : @""];
}

NSDictionary<NSString *, id> *LSStoreParse(NSData *data)
{
    const uint8_t *b = data.bytes;
    size_t n = data.length;
    if (n < kLSMinStoreBytes || n > kLSMaxStoreBytes || !b || memcmp(b, "bdsl", 4) != 0) {
        return nil;
    }
    NSRange heapRange = [data rangeOfData:[NSData dataWithBytes:"<string>" length:8]
                                  options:0 range:NSMakeRange(0, n)];
    size_t heap = heapRange.location == NSNotFound ? 0 : heapRange.location;

    // Pass 1: Bundle and plug-in records of every known layout, and which
    // string ids they need. The layout that maps the most containers wins.
    const uint32_t kIDs = kLSMaxStringID;
    size_t bitsetBytes = kIDs / 8;
    uint8_t *need = calloc(bitsetBytes, 1), *inHeap = calloc(bitsetBytes, 1);
    NSMutableArray<NSMutableData *> *layoutRecs = [NSMutableArray new], *layoutPlugins = [NSMutableArray new];
    for (size_t l = 0; l < kLSLayoutCount; l++) {
        [layoutRecs addObject:[NSMutableData new]];
        [layoutPlugins addObject:[NSMutableData new]];
    }
    if (!need || !inHeap) {
        free(need);
        free(inHeap);
        return nil;
    }

    BOOL tooManyRecords = NO;
    for (size_t o = 0; o + 8 + kLSMaxRecordSize <= n && !tooManyRecords; o += 4) {
        uint32_t size = ls_rd32(b + o + 4);
        const uint8_t *u = b + o + 8;
        for (size_t l = 0; l < kLSLayoutCount; l++) {
            const LSLayout *L = &kLSLayouts[l];
            if (size == L->pluginSize) {
                NSMutableData *plugins = layoutPlugins[l];
                uint32_t p[2] = { ls_rd32(u + L->pluginBundleID), ls_rd32(u + L->pluginContainer) };
                if (p[0] && !(p[0] & 3) && (p[0] >> 2) < kIDs && p[1] && !(p[1] & 3) && (p[1] >> 2) < kIDs &&
                    plugins.length / sizeof(p) < kLSMaxBundleRecords) {
                    [plugins appendBytes:p length:sizeof(p)];
                    for (int i = 0; i < 2; i++) need[(p[i] >> 2) / 8] |= 1 << ((p[i] >> 2) % 8);
                }
            }
            if (size != L->bundleSize) continue;
            NSMutableData *recs = layoutRecs[l];
            if (recs.length / (5 * sizeof(uint32_t)) >= kLSMaxBundleRecords) {
                tooManyRecords = YES;
                break;
            }
            uint32_t r[5] = { ls_rd32(u + L->bundleID), ls_rd32(u + L->name), ls_rd32(u + L->displayName),
                              ls_rd32(u + L->container), ls_rd32(u + L->bundlePath) };
            if (!r[0] || (r[0] & 3) || (r[0] >> 2) >= kIDs) continue;
            [recs appendBytes:r length:sizeof(r)];
            for (int i = 0; i < 5; i++) {
                if (r[i] && !(r[i] & 3) && (r[i] >> 2) < kIDs)
                    need[(r[i] >> 2) / 8] |= 1 << ((r[i] >> 2) % 8);
            }
        }
    }
    if (tooManyRecords) {
        free(need);
        free(inHeap);
        return nil;
    }

    // Pass 2: the strings, preferring copies inside the string table. On
    // iOS 26 container paths live in a second table whose ids overlap the
    // string table's, so path-shaped strings are also kept by id on their
    // own (an id with two different paths is unusable).
    NSMutableDictionary<NSNumber *, NSString *> *strings = [NSMutableDictionary new];
    NSMutableDictionary<NSNumber *, id> *pathStrings = [NSMutableDictionary new];
    NSMutableDictionary<NSNumber *, id> *appPathStrings = [NSMutableDictionary new];
    NSUInteger decodedStringBytes = 0;
    BOOL tooManyStrings = NO;
    for (size_t o = 0; o <= n - 8; o += 4) {
        uint32_t sid = ls_rd32(b + o);
        if (!sid || sid >= kIDs || !(need[sid / 8] & (1 << (sid % 8)))) continue;
        BOOL here = o >= heap, had = strings[@(sid)] != nil;
        BOOL keepGeneral = !had || (here && !(inHeap[sid / 8] & (1 << (sid % 8))));
        uint32_t peekLen = o + 8 <= n ? ls_rd32(b + o + 4) : 0;
        BOOL maybePath = peekLen >= 6 && peekLen < 0x400 && o + 8 < n && b[o + 8] == '/';
        if (!keepGeneral && !maybePath) continue;
        NSString *s = ls_cs_string(b, n, o);
        if (!s) continue;
        if (maybePath) {
            NSMutableDictionary *table = [s containsString:@"/mobile/Containers/Data/"] ? pathStrings
                : ([s hasSuffix:@".app"] || [s hasSuffix:@".app/"]) ? appPathStrings : nil;
            id previous = table[@(sid)];
            if (table && !previous) table[@(sid)] = s;
            else if (table && ![previous isEqual:s]) table[@(sid)] = NSNull.null;
        }
        if (!keepGeneral) continue;
        if (!had && (strings.count >= kLSMaxDecodedStrings ||
                     s.length > kLSMaxDecodedStringBytes - decodedStringBytes)) {
            tooManyStrings = YES;
            break;
        }
        strings[@(sid)] = s;
        if (!had) decodedStringBytes += s.length;
        if (here) inHeap[sid / 8] |= 1 << (sid % 8);
    }
    free(need);
    free(inHeap);
    if (tooManyStrings) return nil;

    NSUInteger anyRecords = 0;
    for (size_t l = 0; l < kLSLayoutCount; l++) {
        anyRecords += layoutRecs[l].length / (5 * sizeof(uint32_t));
    }
    NSDictionary *display = nil, *bundleName = nil, *containers = nil, *bundlePaths = nil;
    size_t chosen = 0;
    BOOL autoLayout = NO;
    NSString *autoDescription = nil, *hint = nil;
    NSUInteger folderCount = 0;
    if (anyRecords) {
    NSString *(^pathFor)(uint32_t) = ^NSString *(uint32_t ref) {
        id path = pathStrings[@(ref >> 2)];
        if (path == NSNull.null) return nil;
        return path ?: strings[@(ref >> 2)];
    };
    for (size_t l = 0; l < kLSLayoutCount; l++) {
        NSMutableDictionary *layoutDisplay = [NSMutableDictionary new], *layoutBundleName = [NSMutableDictionary new];
        NSMutableDictionary *layoutBundlePaths = [NSMutableDictionary new];
        NSMutableDictionary<NSString *, id> *layoutContainers = [NSMutableDictionary new];
        // A path claimed by two different bundle ids is left out rather
        // than guessed. Plug-in records only claim extension containers
        // and bundle records only app containers.
        void (^claim)(NSString *, NSString *, NSString *) = ^(NSString *path, NSString *bid, NSString *kind) {
            if ([path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
            if ([path hasPrefix:@"/var/"]) path = [@"/private" stringByAppendingString:path];
            if (!ls_is_data_container_path(path) || !ls_looks_like_bundle_id(bid) || ![path containsString:kind]) return;
            id known = layoutContainers[path];
            if (!known) layoutContainers[path] = bid;
            else if (![known isEqual:bid]) layoutContainers[path] = NSNull.null;
        };
        NSData *plugins = layoutPlugins[l], *recs = layoutRecs[l];
        const uint32_t *pr = plugins.bytes;
        for (NSUInteger i = 0; i < plugins.length / sizeof(uint32_t); i += 2)
            claim(pathFor(pr[i + 1]), strings[@(pr[i] >> 2)], @"/Data/PluginKitPlugin/");
        const uint32_t *r = recs.bytes;
        for (NSUInteger i = 0; i < recs.length / sizeof(uint32_t); i += 5) {
            NSString *bid = strings[@(r[i] >> 2)];
            if (!ls_looks_like_bundle_id(bid)) continue;
            if (r[i + 3] && !(r[i + 3] & 3)) claim(pathFor(r[i + 3]), bid, @"/Data/Application/");
            NSString *nm = (r[i + 1] & 3) ? nil : strings[@(r[i + 1] >> 2)];
            NSString *dn = (r[i + 2] & 3) ? nil : strings[@(r[i + 2] >> 2)];
            NSString *safeDisplay = ls_safe_name(dn);
            NSString *safeBundleName = ls_safe_name(nm);
            if (safeDisplay && !layoutDisplay[bid]) layoutDisplay[bid] = safeDisplay;
            if (safeBundleName && !layoutBundleName[bid]) layoutBundleName[bid] = safeBundleName;
            id appPath = (r[i + 4] && !(r[i + 4] & 3)) ? appPathStrings[@(r[i + 4] >> 2)] : nil;
            if ([appPath isKindOfClass:NSString.class] && !layoutBundlePaths[bid]) {
                NSString *clean = [appPath hasSuffix:@"/"] ? [appPath substringToIndex:[appPath length] - 1] : appPath;
                if ([clean hasPrefix:@"/var/"]) clean = [@"/private" stringByAppendingString:clean];
                layoutBundlePaths[bid] = clean;
            }
        }
        for (NSString *path in layoutContainers.allKeys)
            if (layoutContainers[path] == NSNull.null) [layoutContainers removeObjectForKey:path];
        if (!containers || layoutContainers.count > containers.count ||
            (layoutContainers.count == containers.count && layoutDisplay.count > display.count)) {
            display = layoutDisplay;
            bundleName = layoutBundleName;
            containers = layoutContainers;
            bundlePaths = layoutBundlePaths;
            chosen = l;
        }
    }
    } // anyRecords

    // A known layout that maps only a small part of the container
    // folders in the store is the wrong one (its names are wrong too):
    // a new iOS release moved the layout. Work the layout out from the
    // store itself; only a result mapping at least half of the
    // container path references replaces the known-layout map.
    NSUInteger appFolderCount = 0, appMappedCount = 0;
    {
        NSSet<NSString *> *folders = ls_container_folders(b, n);
        folderCount = folders.count;
        for (NSString *path in folders)
            if ([path containsString:@"/Data/Application/"]) appFolderCount++;
        for (NSString *path in containers)
            if ([path containsString:@"/Data/Application/"]) appMappedCount++;
        // Judge the known layout on app containers, not the total:
        // on iOS 27.3 RC layout 27.3b maps 954 plug-in containers and
        // (almost) no app containers, which passes a total-count gate
        // while leaving every app container unidentified.
        BOOL knownFails = (folderCount >= 20 && containers.count * 2 < folderCount) ||
                          (appFolderCount >= 20 && appMappedCount * 2 < appFolderCount);
        if (knownFails || !containers) {
            NSData *pathRefs = ls_container_path_refs(b, n);
            NSDictionary *autoContainers = nil;
            NSString *description = nil;
            NSUInteger autoAppMapped = 0;
            if (ls_auto_layout(b, n, heap, pathRefs, &autoContainers, &description)) {
                for (NSString *path in autoContainers)
                    if ([path containsString:@"/Data/Application/"]) autoAppMapped++;
            }
            if (autoContainers && autoAppMapped > appMappedCount &&
                (appFolderCount < 20 || autoAppMapped * 2 >= appFolderCount)) {
                // Merge: known-layout claims stay, worked-out claims
                // fill the gaps; a path both claim differently is
                // dropped rather than guessed.
                NSMutableDictionary<NSString *, id> *merged =
                    [NSMutableDictionary dictionaryWithDictionary:containers ?: @{}];
                for (NSString *path in autoContainers) {
                    id known = merged[path];
                    if (!known) merged[path] = autoContainers[path];
                    else if (![known isEqual:autoContainers[path]]) merged[path] = NSNull.null;
                }
                for (NSString *path in merged.allKeys)
                    if (merged[path] == NSNull.null) [merged removeObjectForKey:path];
                containers = merged;
                appMappedCount = 0;
                for (NSString *path in containers)
                    if ([path containsString:@"/Data/Application/"]) appMappedCount++;
                autoLayout = YES;
                autoDescription = description;
                // Names from a partly wrong layout are not trustworthy.
                display = @{};
                bundleName = @{};
                bundlePaths = @{};
            } else {
                hint = ls_layout_hint(b, n, pathRefs);
            }
        }
    }
    if (!containers && !folderCount) return nil;
    containers = containers ?: @{};

    // App group containers are not mapped to an owner in the store; the
    // store's raw bytes list the group containers of installed apps.
    NSMutableSet<NSString *> *groups = [NSMutableSet set];
    static const char needle[] = "/mobile/Containers/Shared/AppGroup/";
    const uint8_t *cursor = b, *end = b + n;
    while (cursor < end) {
        const uint8_t *hit = memmem(cursor, (size_t)(end - cursor), needle, sizeof(needle) - 1);
        if (!hit) break;
        cursor = hit + sizeof(needle) - 1;
        if ((size_t)(end - cursor) < 36) break;
        NSString *uuid = [[NSString alloc] initWithBytes:cursor length:36 encoding:NSASCIIStringEncoding];
        if (!uuid || ![[NSUUID alloc] initWithUUIDString:uuid]) continue;
        [groups addObject:[@"/private/var/mobile/Containers/Shared/AppGroup/"
                            stringByAppendingString:uuid.uppercaseString]];
    }

    NSString *summary = autoLayout
        ? [NSString stringWithFormat:
            @"store %.1f MB, layout auto (worked out): %@, %lu containers mapped of %lu folders (app %lu of %lu), %lu group containers",
            n / 1048576.0, autoDescription, (unsigned long)containers.count,
            (unsigned long)folderCount, (unsigned long)appMappedCount,
            (unsigned long)appFolderCount, (unsigned long)groups.count]
        : [NSString stringWithFormat:
            @"store %.1f MB, layout %s: %lu names, %lu containers mapped of %lu folders (app %lu of %lu), %lu group containers%@",
            n / 1048576.0, kLSLayouts[chosen].label, (unsigned long)display.count,
            (unsigned long)containers.count, (unsigned long)folderCount,
            (unsigned long)appMappedCount, (unsigned long)appFolderCount,
            (unsigned long)groups.count,
            hint ? [NSString stringWithFormat:@"; %@", hint] : @""];

    return @{
        @"display": display ?: @{},
        @"bundleName": bundleName ?: @{},
        @"containers": containers,
        @"bundlePaths": bundlePaths ?: @{},
        @"groups": groups.allObjects,
        @"summary": summary,
        @"autoLayout": @(autoLayout),
    };
}
