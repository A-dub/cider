/**
 * msgapi.m — the parts of `cider msg` that act on Messages
 *
 * Sending, tapbacks, edit, unsend, typing, read/unread and delete all go
 * through cider's helper inside Messages.app (helper/msghelper.m). This file
 * loads that helper, talks to it, works out who a message is for, and then
 * checks the message history to confirm that what was asked actually happened.
 */

#import "cider.h"
#include <sqlite3.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <sys/errno.h>

// ─────────────────────────────────────────────────────────────────────────────
// Small utilities
// ─────────────────────────────────────────────────────────────────────────────

static int runTool(NSString *path, NSArray *args, NSString **output) {
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = path;
    t.arguments = args;
    NSPipe *out = [NSPipe pipe];
    t.standardOutput = out;
    t.standardError = [NSPipe pipe];
    @try { [t launch]; } @catch (NSException *e) { return -1; }
    NSData *data = [[out fileHandleForReading] readDataToEndOfFile];
    [t waitUntilExit];
    if (output) *output = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    return t.terminationStatus;
}

// The rows of a query (at most `max` of them; 0 = all), each an array of
// NSString / NSNumber / NSData / NSNull. Binds may be NSString or NSNumber.
static NSArray *dbRows(const char *sql, NSArray *binds, NSUInteger max) {
    sqlite3 *db = msgDB();
    if (!db) return nil;
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) != SQLITE_OK) return nil;
    for (NSUInteger i = 0; i < binds.count; i++) {
        id b = binds[i];
        if ([b isKindOfClass:[NSNumber class]]) sqlite3_bind_int64(stmt, (int)i + 1, [b longLongValue]);
        else sqlite3_bind_text(stmt, (int)i + 1, [[b description] UTF8String], -1, SQLITE_TRANSIENT);
    }
    NSMutableArray *rows = [NSMutableArray array];
    while ((max == 0 || rows.count < max) && sqlite3_step(stmt) == SQLITE_ROW) {
        NSMutableArray *row = [NSMutableArray array];
        int n = sqlite3_column_count(stmt);
        for (int i = 0; i < n; i++) {
            switch (sqlite3_column_type(stmt, i)) {
                case SQLITE_INTEGER: [row addObject:@(sqlite3_column_int64(stmt, i))]; break;
                case SQLITE_FLOAT:   [row addObject:@(sqlite3_column_double(stmt, i))]; break;
                case SQLITE_TEXT:    [row addObject:[NSString stringWithUTF8String:(const char *)sqlite3_column_text(stmt, i)] ?: @""]; break;
                case SQLITE_BLOB:    [row addObject:[NSData dataWithBytes:sqlite3_column_blob(stmt, i)
                                                                   length:(NSUInteger)sqlite3_column_bytes(stmt, i)]]; break;
                default:             [row addObject:[NSNull null]];
            }
        }
        [rows addObject:row];
    }
    sqlite3_finalize(stmt);
    return rows;
}

// First row of a query; nil when there is no row.
static NSArray *dbRow(const char *sql, NSArray *binds) {
    return [dbRows(sql, binds, 1) firstObject];
}

static long long dbCount(const char *sql, NSArray *binds) {
    NSArray *row = dbRow(sql, binds);
    return (row.count && [row[0] isKindOfClass:[NSNumber class]]) ? [row[0] longLongValue] : 0;
}

static NSString *chatHandle(NSString *chatGuid) {
    NSRange r = [chatGuid rangeOfString:@";" options:NSBackwardsSearch];
    return r.location == NSNotFound ? chatGuid : [chatGuid substringFromIndex:r.location + 1];
}

static NSString *describeHandle(NSString *handle) {
    NSString *name = ciderContactNameForHandle(handle);
    return (name.length && ![name isEqualToString:handle])
        ? [NSString stringWithFormat:@"%@ (%@)", name, handle] : handle;
}

// ─────────────────────────────────────────────────────────────────────────────
// Recipient allow-list
//
// When CIDER_MSG_ALLOW is set (comma-separated numbers or emails), cider refuses
// to send to, or change anything in, a conversation with anyone else. The test
// suite sets it so a bug can never message the wrong person.
// ─────────────────────────────────────────────────────────────────────────────

static BOOL handleAllowed(NSString *handle) {
    const char *env = getenv("CIDER_MSG_ALLOW");
    if (!env || !*env) return YES;
    for (NSString *part in [@(env) componentsSeparatedByString:@","])
        if (ciderHandlesMatch(part, handle)) return YES;
    fprintf(stderr, "Refused: CIDER_MSG_ALLOW only permits %s, and this is %s.\n",
            env, [handle UTF8String] ?: "(unknown)");
    return NO;
}

// ─────────────────────────────────────────────────────────────────────────────
// Group conversations
//
// A group has no single address. It is named by its chat id
// ("iMessage;+;chat1234…"), by the identifier inside that id ("chat1234…"),
// or by the name the group was given. Messages can keep one row per service
// for the same group, so an identifier or a name can lead to two ids.
// ─────────────────────────────────────────────────────────────────────────────

static BOOL chatIsGroup(NSString *guid) {
    NSArray *row = dbRow("SELECT style FROM chat WHERE guid = ?", @[guid]);
    return row.count && [row[0] isKindOfClass:[NSNumber class]] && [row[0] longLongValue] == 43;
}

static NSString *chatService(NSString *guid) {
    NSArray *row = dbRow("SELECT service_name FROM chat WHERE guid = ?", @[guid]);
    if (row.count && [row[0] isKindOfClass:[NSString class]] && [row[0] length]) return row[0];
    NSRange r = [guid rangeOfString:@";"];
    return r.location == NSNotFound ? @"iMessage" : [guid substringToIndex:r.location];
}

static NSString *chatName(NSString *guid) {
    NSArray *row = dbRow("SELECT display_name FROM chat WHERE guid = ?", @[guid]);
    return (row.count && [row[0] isKindOfClass:[NSString class]] && [row[0] length]) ? row[0] : nil;
}

static NSArray *chatParticipants(NSString *guid) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSArray *r in dbRows("SELECT h.id FROM handle h JOIN chat_handle_join j ON j.handle_id = h.ROWID "
                              "JOIN chat c ON c.ROWID = j.chat_id WHERE c.guid = ? ORDER BY h.id", @[guid], 0))
        if ([r[0] isKindOfClass:[NSString class]]) [out addObject:r[0]];
    return out;
}

static BOOL looksLikeChatIdentifier(NSString *s) {
    if (![s hasPrefix:@"chat"] || s.length < 5) return NO;
    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    return [[s substringFromIndex:4] rangeOfCharacterFromSet:nonDigits].location == NSNotFound;
}

// Identifiers of the groups that were given exactly this name (case does not
// matter). A group with a row per service counts once.
static NSArray *groupIdentifiersNamed(NSString *name) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSArray *r in dbRows("SELECT chat_identifier FROM chat WHERE style = 43 "
                              "AND display_name = ? COLLATE NOCASE GROUP BY chat_identifier", @[name], 0))
        if ([r[0] isKindOfClass:[NSString class]]) [out addObject:r[0]];
    return out;
}

// The id to send to for a group's identifier: its conversation on the service
// that was asked for, or on iMessage when none was, or else its latest one.
static NSString *groupGuidForSend(NSString *identifier, NSString *service, NSString **why) {
    NSArray *rows = dbRows("SELECT c.guid, c.service_name FROM chat c "
                           "LEFT JOIN chat_message_join j ON j.chat_id = c.ROWID "
                           "LEFT JOIN message m ON m.ROWID = j.message_id "
                           "WHERE c.chat_identifier = ? AND c.style = 43 GROUP BY c.ROWID "
                           "ORDER BY MAX(m.date) DESC", @[identifier], 0);
    if (rows.count == 0) {
        if (why) *why = [NSString stringWithFormat:@"there is no group conversation %@", identifier];
        return nil;
    }
    NSString *wanted = service ?: @"iMessage";
    for (NSArray *r in rows)
        if ([r[1] isKindOfClass:[NSString class]] && [r[1] caseInsensitiveCompare:wanted] == NSOrderedSame) return r[0];
    if (service) {
        if (why) *why = [NSString stringWithFormat:@"that group has no %@ conversation", service];
        return nil;
    }
    return rows[0][0];
}

static NSString *describeGroup(NSString *guid) {
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *h in chatParticipants(guid)) [names addObject:ciderContactNameForHandle(h) ?: h];
    NSString *who = names.count ? [names componentsJoinedByString:@", "] : @"nobody else";
    NSString *name = chatName(guid);
    return name ? [NSString stringWithFormat:@"group \"%@\" (%@)", name, who]
                : [NSString stringWithFormat:@"the group of %@", who];
}

// The allow-list for a whole conversation: its one address, or for a group
// every address in it.
static BOOL chatAllowed(NSString *guid) {
    if (!chatIsGroup(guid)) return handleAllowed(chatHandle(guid));
    const char *env = getenv("CIDER_MSG_ALLOW");
    if (!env || !*env) return YES;
    NSArray *allowed = [@(env) componentsSeparatedByString:@","];
    NSArray *people = chatParticipants(guid);
    if (people.count == 0) {
        fprintf(stderr, "Refused: CIDER_MSG_ALLOW is set, and cider cannot tell who is in this group.\n");
        return NO;
    }
    for (NSString *h in people) {
        BOOL ok = NO;
        for (NSString *part in allowed) if (ciderHandlesMatch(part, h)) { ok = YES; break; }
        if (!ok) {
            fprintf(stderr, "Refused: CIDER_MSG_ALLOW only permits %s, and this group includes %s.\n",
                    env, [h UTF8String]);
            return NO;
        }
    }
    return YES;
}

// ─────────────────────────────────────────────────────────────────────────────
// Which conversation
// ─────────────────────────────────────────────────────────────────────────────

static NSString *chatForHandle(NSString *handle) {
    NSArray *row = dbRow(
        "SELECT c.guid FROM chat c "
        "LEFT JOIN chat_message_join j ON j.chat_id = c.ROWID "
        "LEFT JOIN message m ON m.ROWID = j.message_id "
        "WHERE c.chat_identifier = ? GROUP BY c.ROWID "
        "ORDER BY MAX(m.date) DESC LIMIT 1", @[handle]);
    return row.count ? row[0] : nil;
}

// A conversation named by: a full chat id, a group's identifier or name, its
// number in `cider msg list`, a phone number or email in any common spelling,
// or a contact name when that name leads to exactly one conversation.
NSString *msgResolveChatGUID(const char *input, NSString **why) {
    if (!input || !msgDB()) return nil;
    NSString *s = [[NSString stringWithUTF8String:input]
                   stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0) return nil;
    if ([s containsString:@";"]) return s;
    if (looksLikeChatIdentifier(s)) {
        NSString *guid = chatForHandle(s);
        if (!guid && why) *why = [NSString stringWithFormat:@"there is no conversation %@", s];
        return guid;
    }

    // A short plain number is a position in the conversation list
    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    if (s.length <= 5 && [s rangeOfCharacterFromSet:nonDigits].location == NSNotFound) {
        int idx = [s intValue];
        if (idx > 0) {
            NSArray *row = dbRow(
                "SELECT c.guid FROM chat c "
                "JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID "
                "JOIN message m ON m.ROWID = cmj.message_id "
                "GROUP BY c.ROWID ORDER BY MAX(m.date) DESC LIMIT 1 OFFSET ?", @[@(idx - 1)]);
            if (row.count) return row[0];
            if (why) *why = [NSString stringWithFormat:@"there is no conversation number %d", idx];
            return nil;
        }
    }

    if (ciderLooksLikeHandle(s)) {
        NSMutableArray *tries = [NSMutableArray arrayWithObject:s];
        NSString *norm = ciderNormalizeHandle(s);
        if (norm && ![tries containsObject:norm]) [tries addObject:norm];
        if ([norm hasPrefix:@"+1"] && norm.length == 12) [tries addObject:[norm substringFromIndex:2]];
        for (NSString *t in tries) {
            NSString *guid = chatForHandle(t);
            if (guid) return guid;
        }
        if (why) *why = [NSString stringWithFormat:@"there is no conversation with %@", norm ?: s];
        return nil;
    }

    // A name: fine if it leads to exactly one conversation
    NSString *err = nil;
    NSArray *cands = ciderContactCandidates(s, &err);
    NSMutableArray *guids = [NSMutableArray array], *lines = [NSMutableArray array];
    for (NSDictionary *c in cands) {
        NSString *guid = chatForHandle(c[@"handle"]);
        if (!guid || [guids containsObject:guid]) continue;
        [guids addObject:guid];
        [lines addObject:[NSString stringWithFormat:@"  %@ — %@ %@", c[@"name"], c[@"label"], c[@"handle"]]];
    }
    // A group that was given exactly this name counts as well, and cider does
    // not choose between a person and a group either.
    NSArray *groups = groupIdentifiersNamed(s);
    if (groups.count && guids.count) {
        if (why) *why = [NSString stringWithFormat:@"\"%@\" is the name of a group and also matches a contact; "
                         @"use the number, or the group's chat id from 'cider msg list --json':\n%@",
                         s, [lines componentsJoinedByString:@"\n"]];
        return nil;
    }
    if (guids.count == 1) return guids[0];
    if (groups.count == 1) return chatForHandle(groups[0]);
    if (groups.count > 1) {
        if (why) *why = [NSString stringWithFormat:@"%lu group conversations are named \"%@\"; "
                         @"use the chat id from 'cider msg list --json' instead",
                         (unsigned long)groups.count, s];
        return nil;
    }
    if (!cands) { if (why) *why = err; return nil; }
    if (why) {
        *why = guids.count == 0
            ? [NSString stringWithFormat:@"no conversation found for \"%@\"", s]
            : [NSString stringWithFormat:@"\"%@\" matches %lu conversations; use the number instead:\n%@",
               s, (unsigned long)guids.count, [lines componentsJoinedByString:@"\n"]];
    }
    return nil;
}

static NSString *requireChat(const char *chatRef) {
    NSString *why = nil;
    NSString *guid = msgResolveChatGUID(chatRef, &why);
    if (!guid) {
        fprintf(stderr, "Error: %s\n", why ? [why UTF8String] : "conversation not found");
        return nil;
    }
    if ([guid containsString:@";"] && dbCount("SELECT COUNT(*) FROM chat WHERE guid = ?", @[guid]) == 0) {
        fprintf(stderr, "Error: there is no conversation %s\n", [guid UTF8String]);
        return nil;
    }
    return chatAllowed(guid) ? guid : nil;
}

// ─────────────────────────────────────────────────────────────────────────────
// Who a new message is for
// ─────────────────────────────────────────────────────────────────────────────

static NSString *lastMessaged(NSString *handle) {
    NSArray *row = dbRow("SELECT MAX(m.date) FROM message m JOIN handle h ON m.handle_id = h.ROWID "
                         "WHERE h.id = ?", @[handle]);
    if (!row.count || ![row[0] isKindOfClass:[NSNumber class]] || [row[0] longLongValue] == 0) return nil;
    NSDate *d = [NSDate dateWithTimeIntervalSinceReferenceDate:[row[0] longLongValue] / 1e9];
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"MMM d, yyyy";
    return [f stringFromDate:d];
}

static NSString *candidateLine(NSDictionary *c) {
    NSString *who = [c[@"org"] length] && ![c[@"org"] isEqualToString:c[@"name"]]
        ? [NSString stringWithFormat:@"%@ (%@)", c[@"name"], c[@"org"]] : c[@"name"];
    NSString *last = lastMessaged(c[@"handle"]);
    return [NSString stringWithFormat:@"%@ — %@ %@ · %@", who, c[@"label"], c[@"handle"],
            last ? [@"last message " stringByAppendingString:last] : @"never messaged"];
}

static void printCandidates(FILE *out, NSString *query, NSArray *cands) {
    fprintf(out, "%lu matches for \"%s\":\n", (unsigned long)cands.count, [query UTF8String]);
    for (NSUInteger i = 0; i < cands.count; i++)
        fprintf(out, "  %lu. %s\n", (unsigned long)(i + 1), [candidateLine(cands[i]) UTF8String]);
}

// Turn what the person typed into one address. Returns nil with *rc set:
// 1 = error, 2 = several people or numbers match and a choice is needed.
// cider never chooses between two different people on its own.
// When no contact matches and exactly one group was given that name, returns
// nil with that group's identifier in *group. A name that is both a contact
// and a group is a choice too.
static NSString *resolveRecipient(NSString *input, NSInteger pick, NSString **shown, NSString **group, int *rc) {
    input = [input stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (ciderLooksLikeHandle(input)) {
        NSString *h = ciderNormalizeHandle(input);
        if (shown) *shown = describeHandle(h);
        return h;
    }
    NSString *err = nil;
    NSArray *cands = ciderContactCandidates(input, &err);
    if (!cands) {
        fprintf(stderr, "Error: %s\n", [err UTF8String] ?: "could not read Contacts");
        *rc = 1; return nil;
    }
    NSArray *groups = groupIdentifiersNamed(input);
    if (groups.count && cands.count && pick <= 0) {
        printCandidates(stderr, input, cands);
        fprintf(stderr, "\"%s\" is also the name of a group. Nothing was sent. For the person use --pick N or the number; "
                        "for the group use its chat id from 'cider msg list --json'.\n", [input UTF8String]);
        *rc = 2; return nil;
    }
    if (cands.count == 0) {
        if (groups.count == 1 && group) { *group = groups[0]; return nil; }
        if (groups.count > 1) {
            fprintf(stderr, "Error: %lu group conversations are named \"%s\". Nothing was sent; "
                            "use the chat id from 'cider msg list --json'.\n",
                    (unsigned long)groups.count, [input UTF8String]);
            *rc = 1; return nil;
        }
        fprintf(stderr, "Error: no contact with a phone number or email matches \"%s\", and no group has that name.\n",
                [input UTF8String]);
        *rc = 1; return nil;
    }
    NSDictionary *chosen = nil;
    if (pick > 0) {
        if ((NSUInteger)pick > cands.count) {
            printCandidates(stderr, input, cands);
            fprintf(stderr, "Error: --pick %ld is not on that list.\n", (long)pick);
            *rc = 1; return nil;
        }
        chosen = cands[(NSUInteger)pick - 1];
    } else if (cands.count == 1) {
        chosen = cands[0];
    } else {
        // One person with several numbers: use the one already in use, if
        // exactly one is. Several people: always ask.
        NSMutableSet *people = [NSMutableSet set];
        NSMutableArray *used = [NSMutableArray array];
        for (NSDictionary *c in cands) {
            [people addObject:c[@"contactId"]];
            if (lastMessaged(c[@"handle"])) [used addObject:c];
        }
        if (people.count == 1 && used.count == 1) {
            chosen = used[0];
        } else if (isatty(STDIN_FILENO) && isatty(STDERR_FILENO)) {
            printCandidates(stderr, input, cands);
            fprintf(stderr, "Which one? [1-%lu]: ", (unsigned long)cands.count);
            char buf[32] = {0};
            int n = fgets(buf, sizeof(buf), stdin) ? atoi(buf) : 0;
            if (n < 1 || (NSUInteger)n > cands.count) {
                fprintf(stderr, "Cancelled.\n");
                *rc = 1; return nil;
            }
            chosen = cands[(NSUInteger)n - 1];
        } else {
            printCandidates(stderr, input, cands);
            fprintf(stderr, "Nothing was sent. Pick one with --pick N, or use the number itself.\n");
            *rc = 2; return nil;
        }
    }
    if (shown) *shown = [NSString stringWithFormat:@"%@ (%@ %@)", chosen[@"name"], chosen[@"label"], chosen[@"handle"]];
    return chosen[@"handle"];
}

int cmdMsgLookup(NSString *query, BOOL jsonOut) {
    if (ciderLooksLikeHandle(query)) {
        NSString *h = ciderNormalizeHandle(query);
        NSString *name = ciderContactNameForHandle(h);
        BOOL known = ![name isEqualToString:h];
        NSString *last = lastMessaged(h);
        if (jsonOut) {
            printf("[{\"pick\":1,\"name\":\"%s\",\"org\":\"\",\"label\":\"\",\"handle\":\"%s\",\"lastMessage\":%s}]\n",
                   [jsonEscapeString(known ? name : @"") UTF8String], [jsonEscapeString(h) UTF8String],
                   last ? [[NSString stringWithFormat:@"\"%@\"", jsonEscapeString(last)] UTF8String] : "null");
        } else {
            printf("%s — %s · %s\n", [h UTF8String], known ? [name UTF8String] : "not in Contacts",
                   last ? [[@"last message " stringByAppendingString:last] UTF8String] : "never messaged");
        }
        return 0;
    }
    NSString *err = nil;
    NSArray *cands = ciderContactCandidates(query, &err);
    if (!cands) { fprintf(stderr, "Error: %s\n", [err UTF8String] ?: "could not read Contacts"); return 1; }
    if (jsonOut) {
        printf("[");
        for (NSUInteger i = 0; i < cands.count; i++) {
            NSDictionary *c = cands[i];
            NSString *last = lastMessaged(c[@"handle"]);
            printf("%s\n  {\"pick\":%lu,\"name\":\"%s\",\"org\":\"%s\",\"label\":\"%s\",\"handle\":\"%s\",\"lastMessage\":%s}",
                   i ? "," : "", (unsigned long)(i + 1),
                   [jsonEscapeString(c[@"name"]) UTF8String], [jsonEscapeString(c[@"org"]) UTF8String],
                   [jsonEscapeString(c[@"label"]) UTF8String], [jsonEscapeString(c[@"handle"]) UTF8String],
                   last ? [[NSString stringWithFormat:@"\"%@\"", jsonEscapeString(last)] UTF8String] : "null");
        }
        printf("%s]\n", cands.count ? "\n" : "");
        return cands.count ? 0 : 1;
    }
    if (cands.count == 0) {
        fprintf(stderr, "No contact with a phone number or email matches \"%s\".\n", [query UTF8String]);
        return 1;
    }
    printCandidates(stdout, query, cands);
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// The helper inside Messages
// ─────────────────────────────────────────────────────────────────────────────

static NSString *mailboxDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Containers/com.apple.MobileSMS/Data/tmp/cider-msg"];
}

static NSDictionary *helperCall(NSDictionary *req, NSTimeInterval timeout) {
    NSString *dir = mailboxDir();
    NSString *rid = [[NSUUID UUID] UUIDString];
    NSData *data = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
    NSString *tmp = [dir stringByAppendingPathComponent:[@".tmp-" stringByAppendingString:rid]];
    NSString *reqPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"req-%@.json", rid]];
    NSString *resPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"res-%@.json", rid]];
    if (!data || ![data writeToFile:tmp atomically:NO]) return nil;
    if (rename([tmp fileSystemRepresentation], [reqPath fileSystemRepresentation]) != 0) {
        unlink([tmp fileSystemRepresentation]);
        return nil;
    }
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    NSFileManager *fm = [NSFileManager defaultManager];
    while ([deadline timeIntervalSinceNow] > 0) {
        NSData *res = [NSData dataWithContentsOfFile:resPath];
        if (res.length) {
            [fm removeItemAtPath:resPath error:nil];
            id json = [NSJSONSerialization JSONObjectWithData:res options:0 error:nil];
            return [json isKindOfClass:[NSDictionary class]] ? json : nil;
        }
        usleep(40000);
    }
    [fm removeItemAtPath:reqPath error:nil];
    return nil;
}

static NSDictionary *helperStatus(void) {
    NSData *data = [NSData dataWithContentsOfFile:[mailboxDir() stringByAppendingPathComponent:@"helper.json"]];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    pid_t pid = (pid_t)[json[@"pid"] intValue];
    if (pid <= 0 || (kill(pid, 0) != 0 && errno != EPERM)) return nil;
    return json;
}

static BOOL helperAlive(void) {
    NSDictionary *st = helperStatus();
    if (!st || [st[@"version"] intValue] < CIDER_MSG_HELPER_VERSION) return NO;
    NSDictionary *pong = helperCall(@{@"action": @"ping"}, 4.0);
    return [pong[@"ok"] boolValue];
}

static NSString *helperLibraryPath(void) {
    NSMutableArray *tries = [NSMutableArray array];
    const char *env = getenv("CIDER_MSG_HELPER");
    if (env && *env) [tries addObject:@(env)];
    char buf[4096]; uint32_t size = sizeof(buf);
    if (_NSGetExecutablePath(buf, &size) == 0) {
        NSString *exeDir = [[[NSString stringWithUTF8String:buf] stringByResolvingSymlinksInPath]
                            stringByDeletingLastPathComponent];
        [tries addObject:[exeDir stringByAppendingPathComponent:@"cider-msg-helper.dylib"]];
        [tries addObject:[[exeDir stringByDeletingLastPathComponent]
                          stringByAppendingPathComponent:@"lib/cider/cider-msg-helper.dylib"]];
    }
    [tries addObject:@"/usr/local/lib/cider/cider-msg-helper.dylib"];
    for (NSString *p in tries)
        if ([[NSFileManager defaultManager] isReadableFileAtPath:p]) return p;
    return nil;
}

static BOOL messagesRunning(void) {
    return runTool(@"/usr/bin/pgrep", @[@"-x", @"Messages"], NULL) == 0;
}

static void quitMessages(void) {
    runTool(@"/usr/bin/killall", @[@"Messages"], NULL);
    for (int i = 0; i < 100 && messagesRunning(); i++) usleep(100000);
}

// Make sure Messages is running with the helper loaded, restarting it if not.
static BOOL helperEnsure(void) {
    if (helperAlive()) return YES;
    NSString *lib = helperLibraryPath();
    if (!lib) {
        fprintf(stderr, "Error: cider-msg-helper.dylib was not found next to the cider program.\n"
                        "Build it with 'make', or point CIDER_MSG_HELPER at it.\n");
        return NO;
    }
    if (getenv("CIDER_MSG_NO_RESTART")) {
        fprintf(stderr, "Error: cider's helper is not loaded in Messages, and CIDER_MSG_NO_RESTART is set.\n");
        return NO;
    }
    fprintf(stderr, "Restarting Messages to load cider's helper…\n");
    quitMessages();
    [[NSFileManager defaultManager] removeItemAtPath:[mailboxDir() stringByAppendingPathComponent:@"helper.json"] error:nil];
    runTool(@"/usr/bin/open", @[@"-g", @"-a", @"Messages", @"--env",
                                [@"DYLD_INSERT_LIBRARIES=" stringByAppendingString:lib]], NULL);
    for (int i = 0; i < 60; i++) {
        usleep(500000);
        if (helperStatus() && helperAlive()) return YES;
    }
    NSString *sip = nil;
    runTool(@"/usr/bin/csrutil", @[@"status"], &sip);
    if ([sip containsString:@"enabled"]) {
        fprintf(stderr, "Error: the helper did not load because System Integrity Protection is on.\n"
                        "Tapbacks, edit, unsend, typing, read/unread and delete need it off\n"
                        "(Recovery mode → Terminal → csrutil disable). Reading and plain sending do not.\n");
    } else {
        fprintf(stderr, "Error: Messages started but cider's helper did not answer.\n");
    }
    return NO;
}

int cmdMsgHelper(const char *action) {
    NSString *a = action ? @(action) : @"status";
    if ([a isEqualToString:@"status"]) {
        NSDictionary *st = helperStatus();
        if (st && helperAlive()) {
            printf("Helper is loaded in Messages (pid %d, version %d).\n", [st[@"pid"] intValue], [st[@"version"] intValue]);
            return 0;
        }
        if (st && [st[@"version"] intValue] < CIDER_MSG_HELPER_VERSION) {
            printf("An older helper (version %d) is loaded in Messages. cider replaces it, restarting\n"
                   "Messages once, the next time a command needs it, or run 'cider msg helper start'.\n",
                   [st[@"version"] intValue]);
            return 1;
        }
        printf("Helper is not loaded. It loads by itself the first time a command needs it,\n"
               "or run 'cider msg helper start'.\n");
        return 1;
    }
    if ([a isEqualToString:@"start"]) {
        if (!helperEnsure()) return 1;
        printf("✓ Helper is loaded in Messages.\n");
        return 0;
    }
    if ([a isEqualToString:@"stop"]) {
        quitMessages();
        runTool(@"/usr/bin/open", @[@"-g", @"-a", @"Messages"], NULL);
        printf("✓ Messages restarted without the helper.\n");
        return 0;
    }
    if ([a isEqualToString:@"path"]) {
        NSString *lib = helperLibraryPath();
        if (!lib) { fprintf(stderr, "Helper library not found.\n"); return 1; }
        printf("%s\n", [lib UTF8String]);
        return 0;
    }
    fprintf(stderr, "Usage: cider msg helper [status|start|stop|path]\n");
    return 1;
}

// The address book as Messages sees it, in the plain form contacts.m reads.
// Used when cider itself is not allowed to read Contacts. nil if unavailable.
NSArray *msgHelperContacts(BOOL startHelper) {
    if (!(startHelper ? helperEnsure() : helperAlive())) return nil;
    NSDictionary *res = helperCall(@{@"action": @"contacts"}, 30.0);
    if (![res[@"ok"] boolValue] || ![res[@"contacts"] isKindOfClass:[NSArray class]]) return nil;
    return res[@"contacts"];
}

// Send a request and print the helper's error if it fails.
static NSDictionary *helperDo(NSDictionary *req, NSTimeInterval timeout) {
    NSDictionary *res = helperCall(req, timeout);
    if (!res) { fprintf(stderr, "Error: no answer from cider's helper in Messages.\n"); return nil; }
    if (![res[@"ok"] boolValue]) {
        fprintf(stderr, "Error: %s\n", [res[@"error"] UTF8String] ?: "Messages refused the request");
        return nil;
    }
    return res;
}

// ─────────────────────────────────────────────────────────────────────────────
// Sending
// ─────────────────────────────────────────────────────────────────────────────

static NSString *asQuote(NSString *s) {
    NSString *e = [s ?: @"" stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    return [e stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
}

// The pre-helper way of sending, kept for Macs where the helper cannot load.
static int appleScriptSend(NSString *handle, NSString *text, NSString *filePath, NSString *service) {
    NSString *what = filePath
        ? [NSString stringWithFormat:@"  set theFile to POSIX file \"%@\"\n  send theFile to targetBuddy\n", asQuote(filePath)]
        : [NSString stringWithFormat:@"  send \"%@\" to targetBuddy\n", asQuote(text)];
    NSString *script = [NSString stringWithFormat:
        @"tell application \"Messages\"\n"
        @"  set targetService to 1st account whose service type = %@\n"
        @"  set targetBuddy to participant \"%@\" of targetService\n%@end tell",
        service, asQuote(handle), what];
    NSString *errMsg = nil;
    runAppleScript(script, &errMsg);
    if (errMsg) { fprintf(stderr, "Send failed: %s\n", [errMsg UTF8String]); return 1; }
    return 0;
}

// Wait for a sent message to show up in the history. Returns 1 sent,
// 0 not seen yet, -1 Messages recorded an error (code in *errCode).
static int waitForSent(NSString *guid, NSTimeInterval timeout, long long *errCode) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while ([deadline timeIntervalSinceNow] > 0) {
        NSArray *row = dbRow("SELECT error, is_sent, is_delivered FROM message WHERE guid = ?", @[guid]);
        if (row.count == 3) {
            long long err = [row[0] longLongValue];
            if (err != 0) { if (errCode) *errCode = err; return -1; }
            if ([row[1] longLongValue] || [row[2] longLongValue]) return 1;
        }
        usleep(250000);
    }
    return 0;
}

static NSString *normalService(NSString *service) {
    if (!service || [service caseInsensitiveCompare:@"iMessage"] == NSOrderedSame) return @"iMessage";
    if ([service caseInsensitiveCompare:@"SMS"] == NSOrderedSame) return @"SMS";
    return nil;
}

static int sendCommon(const char *recipient, NSString *text, NSString *filePath, NSString *service,
                      NSInteger pick, BOOL dryRun, BOOL jsonOut) {
    NSString *svc = normalService(service);
    if (!svc) { fprintf(stderr, "Error: --service must be iMessage or SMS.\n"); return 1; }
    if (!msgDB()) return 1;
    NSString *asked = service ? svc : nil;      // nil when --service was not given

    // <who> is a person, or an existing conversation: a chat id, or a group's
    // identifier or name. A group is sent to as that conversation, on its own
    // service; a conversation with one person is sent to as that person.
    NSString *who = [@(recipient) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *group = nil, *handle = nil, *shown = nil, *why = nil;
    if ([who containsString:@";"]) {
        if (dbCount("SELECT COUNT(*) FROM chat WHERE guid = ?", @[who]) == 0) {
            fprintf(stderr, "Error: there is no conversation %s\n", [who UTF8String]);
            return 1;
        }
        if (chatIsGroup(who)) {
            group = who;
            NSString *own = chatService(group);
            if (asked && [asked caseInsensitiveCompare:own] != NSOrderedSame) {
                fprintf(stderr, "Error: %s is that group's %s conversation. Leave --service out, or use the group's %s chat id.\n",
                        [group UTF8String], [own UTF8String], [asked UTF8String]);
                return 1;
            }
        } else {
            if (!asked && [chatService(who) caseInsensitiveCompare:@"SMS"] == NSOrderedSame) svc = @"SMS";
            who = chatHandle(who);
        }
    } else if (looksLikeChatIdentifier(who)) {
        group = groupGuidForSend(who, asked, &why);
        if (!group) { fprintf(stderr, "Error: %s\n", [why UTF8String]); return 1; }
    }
    if (!group) {
        int rc = 1;
        NSString *named = nil;
        handle = resolveRecipient(who, pick, &shown, &named, &rc);
        if (!handle && !named) return rc;
        if (named) {
            group = groupGuidForSend(named, asked, &why);
            if (!group) { fprintf(stderr, "Error: %s\n", [why UTF8String]); return 1; }
        }
    }
    if (group) { svc = chatService(group); shown = describeGroup(group); }
    NSString *to = group ?: handle;

    NSString *what = filePath ? [filePath lastPathComponent] : text;
    if (dryRun) {
        if (jsonOut && group) {
            NSMutableArray *people = [NSMutableArray array];
            for (NSString *h in chatParticipants(group))
                [people addObject:[NSString stringWithFormat:@"\"%@\"", jsonEscapeString(h)]];
            printf("{\"ok\":true,\"dryRun\":true,\"to\":\"%s\",\"service\":\"%s\",\"group\":true,\"name\":\"%s\",\"participants\":[%s]}\n",
                   [jsonEscapeString(to) UTF8String], [jsonEscapeString(svc) UTF8String],
                   [jsonEscapeString(chatName(group) ?: @"") UTF8String], [[people componentsJoinedByString:@","] UTF8String]);
        } else if (jsonOut) {
            printf("{\"ok\":true,\"dryRun\":true,\"to\":\"%s\",\"service\":\"%s\"}\n",
                   [jsonEscapeString(to) UTF8String], [svc UTF8String]);
        } else {
            printf("Would send to %s via %s: %s\n", [shown UTF8String], [svc UTF8String], [what UTF8String]);
        }
        return 0;
    }
    if (!(group ? chatAllowed(group) : handleAllowed(handle))) return 1;

    if (!helperEnsure()) {
        if (group) {
            fprintf(stderr, "Error: sending to a group conversation needs cider's helper in Messages. Nothing was sent.\n");
            return 1;
        }
        fprintf(stderr, "Falling back to AppleScript…\n");
        if (appleScriptSend(handle, text, filePath, svc) != 0) return 1;
        if (jsonOut) printf("{\"ok\":true,\"to\":\"%s\",\"service\":\"%s\",\"guid\":null}\n",
                            [jsonEscapeString(handle) UTF8String], [svc UTF8String]);
        else printf("✓ Sent to %s via %s\n", [shown UTF8String], [svc UTF8String]);
        return 0;
    }

    NSDictionary *res = nil;
    NSMutableDictionary *req = [NSMutableDictionary dictionaryWithDictionary:
        group ? @{@"chat": group} : @{@"address": handle, @"service": svc}];
    if (filePath) {
        // Messages is sandboxed: hand it a copy inside its own container.
        NSString *drop = [mailboxDir() stringByAppendingPathComponent:
                          [@"out-" stringByAppendingString:[[NSUUID UUID] UUIDString]]];
        NSString *copy = [drop stringByAppendingPathComponent:[filePath lastPathComponent]];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSError *err = nil;
        [fm createDirectoryAtPath:drop withIntermediateDirectories:YES attributes:nil error:nil];
        if (![fm copyItemAtPath:filePath toPath:copy error:&err]) {
            fprintf(stderr, "Error: could not hand the file to Messages: %s\n", [[err localizedDescription] UTF8String]);
            [fm removeItemAtPath:drop error:nil];
            return 1;
        }
        [req addEntriesFromDictionary:@{@"action": @"send_file", @"path": copy, @"filename": [filePath lastPathComponent]}];
        res = helperDo(req, 30.0);
        [fm removeItemAtPath:drop error:nil];
    } else {
        [req addEntriesFromDictionary:@{@"action": @"send", @"text": text}];
        res = helperDo(req, 20.0);
    }
    if (!res) return 1;

    NSString *guid = res[@"guid"];
    long long errCode = 0;
    int state = guid.length ? waitForSent(guid, filePath ? 45.0 : 20.0, &errCode) : 0;
    if (state < 0) {
        fprintf(stderr, "Error: Messages could not deliver it to %s via %s (error %lld).\n",
                [shown UTF8String], [svc UTF8String], errCode);
        return 1;
    }
    if (group && guid.length) {
        // The history must show it in this group and in no other conversation
        NSArray *row = dbRow("SELECT c.chat_identifier, c.guid, m.service FROM message m "
                             "JOIN chat_message_join j ON j.message_id = m.ROWID "
                             "JOIN chat c ON c.ROWID = j.chat_id WHERE m.guid = ?", @[guid]);
        if (row.count == 3 && [row[0] isKindOfClass:[NSString class]] && ![row[0] isEqualToString:chatHandle(group)]) {
            fprintf(stderr, "Error: Messages put the message in %s, not in the group it was meant for (%s).\n",
                    [[row[1] description] UTF8String], [group UTF8String]);
            return 1;
        }
        if (row.count == 3 && [row[2] isKindOfClass:[NSString class]] && [row[2] length]) svc = row[2];
    }
    if (jsonOut) {
        printf("{\"ok\":true,\"to\":\"%s\",\"service\":\"%s\",%s\"guid\":\"%s\",\"confirmed\":%s}\n",
               [jsonEscapeString(to) UTF8String], [jsonEscapeString(svc) UTF8String], group ? "\"group\":true," : "",
               [jsonEscapeString(guid ?: @"") UTF8String], state == 1 ? "true" : "false");
    } else {
        printf("✓ %s %s to %s via %s%s\n  id: %s\n", state == 1 ? "Sent" : "Handed",
               filePath ? [[filePath lastPathComponent] UTF8String] : "message",
               [shown UTF8String], [svc UTF8String],
               state == 1 ? "" : " (Messages has not confirmed it yet)", [guid UTF8String] ?: "");
    }
    return 0;
}

int cmdMsgSend(const char *recipient, NSString *text, NSString *service,
               NSInteger pick, BOOL dryRun, BOOL jsonOut) {
    if (!text || [text length] == 0) {
        fprintf(stderr, "No message text provided.\n");
        return 1;
    }
    return sendCommon(recipient, text, nil, service, pick, dryRun, jsonOut);
}

int cmdMsgAttach(const char *recipient, NSString *filePath, NSString *service,
                 NSInteger pick, BOOL dryRun, BOOL jsonOut) {
    BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:filePath isDirectory:&isDir] || isDir) {
        fprintf(stderr, "File not found: %s\n", [filePath UTF8String]);
        return 1;
    }
    return sendCommon(recipient, nil, filePath, service, pick, dryRun, jsonOut);
}

// ─────────────────────────────────────────────────────────────────────────────
// Acting on one message
// ─────────────────────────────────────────────────────────────────────────────

static BOOL looksLikeMessageID(NSString *s) {
    return s.length >= 32 && [s containsString:@"-"];
}

// {rowid, fromMe, dateEdited, chat} for a message id, or nil.
static NSDictionary *messageInfo(NSString *guid) {
    NSArray *row = dbRow(
        "SELECT m.ROWID, m.is_from_me, m.date_edited, c.guid FROM message m "
        "LEFT JOIN chat_message_join j ON j.message_id = m.ROWID "
        "LEFT JOIN chat c ON c.ROWID = j.chat_id WHERE m.guid = ? LIMIT 1", @[guid]);
    if (row.count != 4) return nil;
    return @{@"rowid": row[0], @"fromMe": row[1], @"dateEdited": row[2],
             @"chat": [row[3] isKindOfClass:[NSString class]] ? row[3] : @""};
}

// Keys of a message's summary record ("ep" = edited parts, "rp" = unsent parts).
static NSDictionary *messageSummary(NSString *guid) {
    NSArray *row = dbRow("SELECT message_summary_info FROM message WHERE guid = ?", @[guid]);
    if (!row.count || ![row[0] isKindOfClass:[NSData class]]) return nil;
    id plist = [NSPropertyListSerialization propertyListWithData:row[0] options:0 format:NULL error:nil];
    return [plist isKindOfClass:[NSDictionary class]] ? plist : nil;
}

static BOOL waitUntil(NSTimeInterval timeout, BOOL (^check)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while ([deadline timeIntervalSinceNow] > 0) {
        if (check()) return YES;
        usleep(250000);
    }
    return check();
}

static NSDictionary *reactionTable(void) {
    return @{@"love": @2000, @"heart": @2000, @"like": @2001, @"thumbsup": @2001,
             @"dislike": @2002, @"thumbsdown": @2002, @"laugh": @2003, @"haha": @2003,
             @"emphasize": @2004, @"emphasis": @2004, @"exclaim": @2004, @"!!": @2004,
             @"question": @2005, @"?": @2005};
}

int cmdMsgReact(const char *chatRef, const char *messageRef, const char *reaction, BOOL remove) {
    if (!msgDB()) return 1;
    NSNumber *base = reaction ? reactionTable()[[@(reaction) lowercaseString]] : nil;
    if (!base) {
        fprintf(stderr, "Error: unknown reaction '%s'. Use love, like, dislike, laugh, emphasize or question.\n",
                reaction ?: "");
        return 1;
    }
    NSString *chat = requireChat(chatRef);
    if (!chat) return 1;

    NSString *msgGuid = messageRef ? @(messageRef) : @"";
    if (!looksLikeMessageID(msgGuid)) {
        int n = [msgGuid intValue];
        if (n < 1) { fprintf(stderr, "Error: give a message id, or N for the Nth most recent message.\n"); return 1; }
        NSArray *row = dbRow(
            "SELECT m.guid FROM message m JOIN chat_message_join j ON j.message_id = m.ROWID "
            "JOIN chat c ON c.ROWID = j.chat_id WHERE c.guid = ? AND m.associated_message_type = 0 "
            "ORDER BY m.date DESC, m.ROWID DESC LIMIT 1 OFFSET ?", @[chat, @(n - 1)]);
        if (!row.count) { fprintf(stderr, "Error: that conversation has no message number %d.\n", n); return 1; }
        msgGuid = row[0];
    } else if (!messageInfo(msgGuid)) {
        fprintf(stderr, "Error: message %s not found.\n", [msgGuid UTF8String]);
        return 1;
    }

    long long type = [base longLongValue] + (remove ? 1000 : 0);
    NSString *pattern = [@"%" stringByAppendingString:msgGuid];
    long long before = dbCount("SELECT COALESCE(MAX(ROWID), 0) FROM message", @[]);
    if (!helperEnsure()) return 1;
    if (!helperDo(@{@"action": @"react", @"chat": chat, @"message": msgGuid, @"part": @0, @"type": @(type)}, 15.0))
        return 1;
    BOOL seen = waitUntil(12.0, ^BOOL{
        return dbCount("SELECT COUNT(*) FROM message WHERE ROWID > ? AND associated_message_type = ? "
                       "AND associated_message_guid LIKE ?", @[@(before), @(type), pattern]) > 0;
    });
    if (!seen) {
        fprintf(stderr, "Error: Messages accepted the reaction but it never appeared in the history.\n");
        return 1;
    }
    printf("✓ %s '%s' %s message %s\n", remove ? "Removed" : "Added",
           [[@(reaction) lowercaseString] UTF8String], remove ? "from" : "on", [msgGuid UTF8String]);
    return 0;
}

// Shared by edit and unsend: find the message, check it is ours to change.
static NSDictionary *requireOwnMessage(const char *msgGuid, const char *verb) {
    if (!msgDB()) return nil;
    NSString *guid = msgGuid ? @(msgGuid) : @"";
    NSDictionary *info = messageInfo(guid);
    if (!info) { fprintf(stderr, "Error: message %s not found.\n", [guid UTF8String]); return nil; }
    if (![info[@"fromMe"] boolValue]) {
        fprintf(stderr, "Error: only messages you sent can be %s.\n", verb);
        return nil;
    }
    if ([info[@"chat"] length] == 0) {
        fprintf(stderr, "Error: message %s is not in a conversation any more.\n", [guid UTF8String]);
        return nil;
    }
    if (!handleAllowed(chatHandle(info[@"chat"]))) return nil;
    return info;
}

int cmdMsgEdit(const char *msgGuid, NSString *newText) {
    if (!newText || newText.length == 0) { fprintf(stderr, "Error: no new text given.\n"); return 1; }
    NSDictionary *info = requireOwnMessage(msgGuid, "edited");
    if (!info) return 1;
    NSString *guid = @(msgGuid);
    long long editedBefore = [info[@"dateEdited"] longLongValue];
    if (!helperEnsure()) return 1;
    if (!helperDo(@{@"action": @"edit", @"chat": info[@"chat"], @"message": guid, @"part": @0, @"text": newText}, 15.0))
        return 1;
    BOOL seen = waitUntil(12.0, ^BOOL{
        NSArray *row = dbRow("SELECT date_edited FROM message WHERE guid = ?", @[guid]);
        return row.count && [row[0] longLongValue] != editedBefore && messageSummary(guid)[@"ep"] != nil;
    });
    if (!seen) {
        fprintf(stderr, "Error: Messages accepted the edit but the history does not show it.\n"
                        "Messages can only be edited for 15 minutes after sending, up to five times.\n");
        return 1;
    }
    printf("✓ Edited message %s\n", [guid UTF8String]);
    return 0;
}

int cmdMsgUnsend(const char *msgGuid) {
    NSDictionary *info = requireOwnMessage(msgGuid, "unsent");
    if (!info) return 1;
    NSString *guid = @(msgGuid);
    if (messageSummary(guid)[@"rp"]) { fprintf(stderr, "Error: that message was already unsent.\n"); return 1; }
    if (!helperEnsure()) return 1;
    if (!helperDo(@{@"action": @"unsend", @"chat": info[@"chat"], @"message": guid, @"part": @0}, 15.0))
        return 1;
    BOOL seen = waitUntil(12.0, ^BOOL{ return messageSummary(guid)[@"rp"] != nil; });
    if (!seen) {
        fprintf(stderr, "Error: Messages accepted the unsend but the history does not show it.\n"
                        "Messages can only be unsent for 2 minutes after sending.\n");
        return 1;
    }
    printf("✓ Unsent message %s\n", [guid UTF8String]);
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// Acting on a conversation
// ─────────────────────────────────────────────────────────────────────────────

static int markChat(const char *chatRef, BOOL unread) {
    if (!msgDB()) return 1;
    NSString *chat = requireChat(chatRef);
    if (!chat || !helperEnsure()) return 1;
    NSDictionary *before = helperDo(@{@"action": @"chat_info", @"chat": chat}, 10.0);
    if (!before) return 1;
    if (!helperDo(@{@"action": unread ? @"unread" : @"read", @"chat": chat}, 10.0)) return 1;
    __block long long now = -1;
    BOOL ok = waitUntil(8.0, ^BOOL{
        NSDictionary *st = helperCall(@{@"action": @"chat_info", @"chat": chat}, 5.0);
        if (![st[@"ok"] boolValue]) return NO;
        now = [st[@"unread"] longLongValue];
        return unread ? now > 0 : now == 0;
    });
    if (!ok) {
        fprintf(stderr, unread
            ? "Error: the conversation is still read. Only a conversation whose last message is from the other person can be marked unread.\n"
            : "Error: the conversation still shows unread messages.\n");
        return 1;
    }
    printf("✓ Marked %s as %s (%lld unread before, %lld now)\n", [describeHandle(chatHandle(chat)) UTF8String],
           unread ? "unread" : "read", [before[@"unread"] longLongValue], now);
    return 0;
}

int cmdMsgRead(const char *chatRef)   { return markChat(chatRef, NO); }
int cmdMsgUnread(const char *chatRef) { return markChat(chatRef, YES); }

int cmdMsgTyping(const char *chatRef, double seconds, BOOL stopOnly) {
    if (!msgDB()) return 1;
    NSString *chat = requireChat(chatRef);
    if (!chat || !helperEnsure()) return 1;
    NSString *who = describeHandle(chatHandle(chat));
    if (stopOnly) {
        if (!helperDo(@{@"action": @"typing", @"chat": chat, @"on": @NO}, 10.0)) return 1;
        printf("✓ Typing indicator off for %s\n", [who UTF8String]);
        return 0;
    }
    if (seconds <= 0) seconds = 5;
    if (seconds > 60) seconds = 60;
    if (!helperDo(@{@"action": @"typing", @"chat": chat, @"on": @YES}, 10.0)) return 1;
    BOOL on = waitUntil(3.0, ^BOOL{
        NSDictionary *st = helperCall(@{@"action": @"chat_info", @"chat": chat}, 5.0);
        return [st[@"typing"] boolValue];
    });
    usleep((useconds_t)(seconds * 1e6));
    if (!helperDo(@{@"action": @"typing", @"chat": chat, @"on": @NO}, 10.0)) return 1;
    if (!on) {
        fprintf(stderr, "Error: Messages did not show the typing indicator as on.\n");
        return 1;
    }
    printf("✓ Showed the typing indicator to %s for %.0f seconds\n", [who UTF8String], seconds);
    return 0;
}

int cmdMsgDelete(const char *chatRef, const char *messageGuid, BOOL assumeYes) {
    if (!msgDB()) return 1;

    if (messageGuid) {
        NSString *guid = @(messageGuid);
        NSDictionary *info = messageInfo(guid);
        if (!info) { fprintf(stderr, "Error: message %s not found.\n", [guid UTF8String]); return 1; }
        if ([info[@"chat"] length] == 0) { fprintf(stderr, "Error: that message is already deleted.\n"); return 1; }
        if (!handleAllowed(chatHandle(info[@"chat"]))) return 1;
        if (!helperEnsure()) return 1;
        if (!helperDo(@{@"action": @"delete_message", @"chat": info[@"chat"], @"message": guid, @"part": @0}, 15.0))
            return 1;
        BOOL gone = waitUntil(12.0, ^BOOL{
            return dbCount("SELECT COUNT(*) FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id "
                           "WHERE m.guid = ?", @[guid]) == 0;
        });
        if (!gone) { fprintf(stderr, "Error: Messages accepted the delete but the message is still there.\n"); return 1; }
        printf("✓ Deleted message %s (it stays in Recently Deleted for 30 days)\n", [guid UTF8String]);
        return 0;
    }

    NSString *chat = requireChat(chatRef);
    if (!chat) return 1;
    long long count = dbCount("SELECT COUNT(*) FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id "
                              "WHERE c.guid = ?", @[chat]);
    if (!assumeYes) {
        printf("Delete the whole conversation with %s (%lld messages)? (y/N) ",
               [describeHandle(chatHandle(chat)) UTF8String], count);
        fflush(stdout);
        char buf[8] = {0};
        if (fgets(buf, sizeof(buf), stdin) == NULL || (buf[0] != 'y' && buf[0] != 'Y')) {
            printf("Cancelled.\n");
            return 0;
        }
    }
    if (!helperEnsure()) return 1;
    if (!helperDo(@{@"action": @"delete_chat", @"chat": chat}, 15.0)) return 1;
    BOOL gone = waitUntil(12.0, ^BOOL{
        return dbCount("SELECT COUNT(*) FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id "
                       "WHERE c.guid = ?", @[chat]) == 0;
    });
    if (!gone) { fprintf(stderr, "Error: Messages accepted the delete but the conversation is still there.\n"); return 1; }
    printf("✓ Deleted the conversation with %s\n", [describeHandle(chatHandle(chat)) UTF8String]);
    return 0;
}
