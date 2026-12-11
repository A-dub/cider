/**
 * imessage.m — iMessage commands for cider
 *
 * Reads from ~/Library/Messages/chat.db (SQLite).
 * Sends via AppleScript (tell application "Messages").
 */

#import "cider.h"
#include <sqlite3.h>

static sqlite3 *g_msgDB = NULL;

// ─────────────────────────────────────────────────────────────────────────────
// Hanging-indent helper: continuation lines align with first line's text
// ─────────────────────────────────────────────────────────────────────────────

static void printHanging(const char *prefix, const char *body) {
    int indent = (int)strlen(prefix);
    const char *p = body;
    BOOL first = YES;
    while (*p) {
        const char *nl = strchr(p, '\n');
        int len = nl ? (int)(nl - p) : (int)strlen(p);
        if (first) {
            printf("%s%.*s\n", prefix, len, p);
            first = NO;
        } else {
            printf("%*s%.*s\n", indent, "", len, p);
        }
        if (!nl) break;
        p = nl + 1;
    }
}

static NSString *describeAttachmentForMessage(int64_t rowid) {
    if (rowid <= 0 || !g_msgDB) return @"attachment";

    const char *sql =
        "SELECT a.transfer_name, a.filename, a.mime_type, a.uti "
        "FROM attachment a "
        "JOIN message_attachment_join maj ON maj.attachment_id = a.ROWID "
        "WHERE maj.message_id = ? "
        "ORDER BY a.ROWID ASC LIMIT 1";

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, sql, -1, &stmt, NULL) != SQLITE_OK) {
        return @"attachment";
    }

    sqlite3_bind_int64(stmt, 1, rowid);

    NSString *label = @"attachment";
    if (sqlite3_step(stmt) == SQLITE_ROW) {
        const char *transferName = (const char *)sqlite3_column_text(stmt, 0);
        const char *filename = (const char *)sqlite3_column_text(stmt, 1);
        const char *mime = (const char *)sqlite3_column_text(stmt, 2);
        const char *uti = (const char *)sqlite3_column_text(stmt, 3);

        NSString *name = nil;
        if (transferName && strlen(transferName) > 0) {
            name = [NSString stringWithUTF8String:transferName];
        } else if (filename && strlen(filename) > 0) {
            name = [[NSString stringWithUTF8String:filename] lastPathComponent];
        }

        NSString *kind = nil;
        if (mime && strncmp(mime, "image/", 6) == 0) kind = @"image";
        else if (mime && strncmp(mime, "video/", 6) == 0) kind = @"video";
        else if (mime && strncmp(mime, "audio/", 6) == 0) kind = @"audio";
        else if (mime && strcmp(mime, "application/pdf") == 0) kind = @"pdf";
        else if (uti && strstr(uti, "contact") != NULL) kind = @"contact";
        else if (uti && strstr(uti, "vcard") != NULL) kind = @"contact";
        else if (uti && strstr(uti, "calendar") != NULL) kind = @"calendar";
        else if (mime && strlen(mime) > 0) kind = [NSString stringWithUTF8String:mime];
        else if (uti && strlen(uti) > 0) kind = [NSString stringWithUTF8String:uti];

        if (name.length > 0) {
            // Transfer names often include an internal GUID prefix; keep the human part.
            NSRange space = [name rangeOfString:@" "];
            if (space.location != NSNotFound && space.location + 1 < name.length) {
                NSString *tail = [name substringFromIndex:space.location + 1];
                if ([tail rangeOfString:@"."] .location != NSNotFound) {
                    name = tail;
                }
            }
        }

        if (name.length > 0 && kind.length > 0) {
            label = [NSString stringWithFormat:@"%@: %@", kind, name];
        } else if (name.length > 0) {
            label = name;
        } else if (kind.length > 0) {
            label = kind;
        }
    }

    sqlite3_finalize(stmt);
    return label;
}

static NSString *displayMsgText(NSString *text, BOOL hasAttach, int64_t rowid) {
    NSString *attachmentLabel = hasAttach ?
        [NSString stringWithFormat:@"[%@]", describeAttachmentForMessage(rowid)] : nil;
    if (!text || text.length == 0) {
        return attachmentLabel ?: @"";
    }

    NSString *objectReplacement = @"\uFFFC";
    if ([text isEqualToString:objectReplacement]) {
        return attachmentLabel ?: @"[object]";
    }

    // Some attachment messages include replacement chars plus private-use junk.
    if (hasAttach) {
        NSString *trimmed = [[text stringByReplacingOccurrencesOfString:objectReplacement
                                                             withString:@""]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length == 0 || [trimmed canBeConvertedToEncoding:NSASCIIStringEncoding] == NO) {
            return attachmentLabel;
        }
        NSString *rendered = [[text stringByReplacingOccurrencesOfString:objectReplacement
                                                              withString:attachmentLabel]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([rendered rangeOfString:@"<U+"].location != NSNotFound) {
            return attachmentLabel;
        }
        return rendered;
    }

    return [text stringByReplacingOccurrencesOfString:objectReplacement
                                           withString:@"[object]"];
}

// ─────────────────────────────────────────────────────────────────────────────
// Database access
// ─────────────────────────────────────────────────────────────────────────────

static NSString *messagesDBPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Messages/chat.db"];
}

// On recent macOS the `text` column is often empty and the words live only in
// `attributedBody`, an archived NSAttributedString. This turns that back into
// plain text.
static NSString *textFromAttributedBody(NSData *data) {
    if (data.length == 0) return nil;
    @try {
        id obj = [NSUnarchiver unarchiveObjectWithData:data];
        if ([obj isKindOfClass:[NSAttributedString class]]) return [(NSAttributedString *)obj string];
        if ([obj isKindOfClass:[NSString class]]) return obj;
    } @catch (NSException *e) {}
    return nil;
}

// SQL function msgtext(text, attributedBody): the message's words, from
// whichever of the two columns has them.
static void sqlMsgText(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    if (argc != 2) { sqlite3_result_null(ctx); return; }
    if (sqlite3_value_type(argv[0]) != SQLITE_NULL && sqlite3_value_bytes(argv[0]) > 0) {
        sqlite3_result_value(ctx, argv[0]);
        return;
    }
    if (sqlite3_value_type(argv[1]) == SQLITE_BLOB) {
        @autoreleasepool {
            NSData *data = [NSData dataWithBytes:sqlite3_value_blob(argv[1])
                                          length:(NSUInteger)sqlite3_value_bytes(argv[1])];
            NSString *text = textFromAttributedBody(data);
            if (text) {
                sqlite3_result_text(ctx, [text UTF8String], -1, SQLITE_TRANSIENT);
                return;
            }
        }
    }
    sqlite3_result_value(ctx, argv[0]);
}

BOOL openMessagesDB(void) {
    if (g_msgDB) return YES;
    NSString *path = messagesDBPath();
    int rc = sqlite3_open_v2([path UTF8String], &g_msgDB,
                             SQLITE_OPEN_READONLY, NULL);
    if (rc != SQLITE_OK) {
        fprintf(stderr, "Cannot open Messages database: %s\n",
                sqlite3_errmsg(g_msgDB));
        fprintf(stderr, "Path: %s\n", [path UTF8String]);
        fprintf(stderr, "Make sure Terminal/cider has Full Disk Access "
                        "in System Preferences > Privacy & Security.\n");
        g_msgDB = NULL;
        return NO;
    }
    sqlite3_create_function(g_msgDB, "msgtext", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
                            NULL, sqlMsgText, NULL, NULL);
    return YES;
}

void closeMessagesDB(void) {
    if (g_msgDB) {
        sqlite3_close(g_msgDB);
        g_msgDB = NULL;
    }
}

// The open message database, for msgapi.m (NULL if it cannot be opened).
struct sqlite3 *msgDB(void) {
    return openMessagesDB() ? g_msgDB : NULL;
}

// ─────────────────────────────────────────────────────────────────────────────
// Date helpers — Messages uses Apple Cocoa epoch (2001-01-01) in nanoseconds
// ─────────────────────────────────────────────────────────────────────────────

static NSDate *dateFromChatDB(int64_t val) {
    if (val == 0) return nil;
    // After ~2017 Apple switched to nanoseconds
    double seconds = (val > 1000000000000) ? (double)val / 1e9 : (double)val;
    return [NSDate dateWithTimeIntervalSinceReferenceDate:seconds];
}

static NSString *formatMsgDate(NSDate *date) {
    if (!date) return @"";
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    [fmt setDateFormat:@"yyyy-MM-dd HH:mm:ss"];
    return [fmt stringFromDate:date];
}

static NSString *formatMsgDateShort(NSDate *date) {
    if (!date) return @"";
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    NSDate *today = [NSDate date];
    NSCalendar *cal = [NSCalendar currentCalendar];
    if ([cal isDate:date inSameDayAsDate:today]) {
        [fmt setDateFormat:@"HH:mm"];
    } else if ([[cal components:NSCalendarUnitDay
                 fromDate:date toDate:today options:0] day] < 7) {
        [fmt setDateFormat:@"EEE HH:mm"];
    } else if ([cal component:NSCalendarUnitYear fromDate:date] ==
               [cal component:NSCalendarUnitYear fromDate:today]) {
        [fmt setDateFormat:@"MMM d"];
    } else {
        [fmt setDateFormat:@"MMM d, yyyy"];
    }
    return [fmt stringFromDate:date];
}

// ─────────────────────────────────────────────────────────────────────────────
// Chat GUID helpers
// ─────────────────────────────────────────────────────────────────────────────

// Resolve a chat identifier — accepts:
//   - Full GUID: "iMessage;-;+1234567890"
//   - Phone number: "+1234567890"
//   - Email: "user@example.com"
//   - Chat index from list: "1", "2", etc.
static NSString *resolveChatGUID(const char *input) {
    // Chat number, phone number in any spelling, email, contact name or full id
    NSString *why = nil;
    NSString *guid = msgResolveChatGUID(input, &why);
    if (!guid && why) fprintf(stderr, "%s\n", [why UTF8String]);
    return guid;
}

// A phone number or email as a contact name, or unchanged when there is no
// match or Contacts cannot be read (see contacts.m).
static NSString *resolveContactName(NSString *handle) {
    return ciderContactNameForHandle(handle);
}

// Build a participant list string for an unnamed group chat.
// Queries chat_handle_join, resolves each handle via resolveContactName.
// Returns "Alice, Bob, Carol" or "Alice, Bob & 3 more" for large groups.
static NSString *groupParticipantNames(int64_t chatRowId) {
    if (!g_msgDB || chatRowId <= 0) return nil;

    const char *sql =
        "SELECT h.id FROM handle h "
        "JOIN chat_handle_join chj ON chj.handle_id = h.ROWID "
        "WHERE chj.chat_id = ? ORDER BY h.id";

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, sql, -1, &stmt, NULL) != SQLITE_OK)
        return nil;

    sqlite3_bind_int64(stmt, 1, chatRowId);

    NSMutableArray *names = [NSMutableArray array];
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        const char *addr = (const char *)sqlite3_column_text(stmt, 0);
        if (addr) {
            NSString *handle = [NSString stringWithUTF8String:addr];
            [names addObject:resolveContactName(handle)];
        }
    }
    sqlite3_finalize(stmt);

    if (names.count == 0) return nil;

    if (names.count <= 3)
        return [names componentsJoinedByString:@", "];

    NSArray *first3 = [names subarrayWithRange:NSMakeRange(0, 3)];
    NSUInteger more = names.count - 3;
    return [NSString stringWithFormat:@"%@ & %lu more",
            [first3 componentsJoinedByString:@", "], (unsigned long)more];
}

// Get display name for a chat.
// Resolution order:
//   1. Named group (style==43, displayName set) → displayName
//   2. Unnamed group (style==43, no displayName) → participant names from handle table
//   3. 1-to-1 → contact name lookup from Contacts.framework → fallback to chatIdent
static NSString *chatDisplayName(const char *guid, const char *chatIdent,
                                  const char *displayName, const char *service,
                                  int64_t chatRowId, int style) {
    BOOL isGroup = (style == 43);

    if (isGroup) {
        if (displayName && strlen(displayName) > 0)
            return [NSString stringWithUTF8String:displayName];
        // Unnamed group — build participant list
        NSString *participants = groupParticipantNames(chatRowId);
        if (participants) return participants;
        // Fallback: chatIdent or guid
        if (chatIdent && strlen(chatIdent) > 0)
            return [NSString stringWithUTF8String:chatIdent];
        return guid ? [NSString stringWithUTF8String:guid] : @"?";
    }

    // 1-to-1: resolve via Contacts
    if (chatIdent && strlen(chatIdent) > 0) {
        NSString *ident = [NSString stringWithUTF8String:chatIdent];
        return resolveContactName(ident);
    }

    return guid ? [NSString stringWithUTF8String:guid] : @"?";
}

// ─────────────────────────────────────────────────────────────────────────────
// msg list — list conversations
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgList(NSUInteger limit, BOOL jsonOutput, NSString *service) {
    if (!openMessagesDB()) return 1;

    NSMutableString *sql = [NSMutableString stringWithString:
        @"SELECT c.ROWID, c.guid, c.chat_identifier, c.display_name, "
        @"c.service_name, c.style, "
        @"(SELECT COUNT(*) FROM chat_message_join WHERE chat_id = c.ROWID) as msg_count, "
        @"(SELECT MAX(m2.date) FROM message m2 "
        @" JOIN chat_message_join cmj2 ON cmj2.message_id = m2.ROWID "
        @" WHERE cmj2.chat_id = c.ROWID) as last_date, "
        @"(SELECT msgtext(m3.text, m3.attributedBody) FROM message m3 "
        @" JOIN chat_message_join cmj3 ON cmj3.message_id = m3.ROWID "
        @" WHERE cmj3.chat_id = c.ROWID ORDER BY m3.date DESC LIMIT 1) as last_msg, "
        @"(SELECT COUNT(*) FROM chat_handle_join WHERE chat_id = c.ROWID) as participant_count "
        @"FROM chat c "];

    if (service) {
        [sql appendFormat:@"WHERE c.service_name = '%@' ", service];
    }

    [sql appendString:@"ORDER BY last_date DESC "];

    if (limit > 0) {
        [sql appendFormat:@"LIMIT %lu", (unsigned long)limit];
    } else {
        [sql appendString:@"LIMIT 50"];
    }

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, [sql UTF8String], -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }

    if (jsonOutput) {
        printf("[\n");
        int idx = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            if (idx > 0) printf(",\n");
            const char *guid = (const char *)sqlite3_column_text(stmt, 1);
            const char *chatIdent = (const char *)sqlite3_column_text(stmt, 2);
            const char *displayName = (const char *)sqlite3_column_text(stmt, 3);
            const char *svc = (const char *)sqlite3_column_text(stmt, 4);
            int style = sqlite3_column_int(stmt, 5);
            int msgCount = sqlite3_column_int(stmt, 6);
            int64_t lastDate = sqlite3_column_int64(stmt, 7);
            const char *lastMsg = (const char *)sqlite3_column_text(stmt, 8);
            int participantCount = sqlite3_column_int(stmt, 9);

            int64_t chatRowId = sqlite3_column_int64(stmt, 0);
            NSDate *date = dateFromChatDB(lastDate);
            NSString *name = chatDisplayName(guid, chatIdent, displayName, svc, chatRowId, style);

            printf("  {\n");
            printf("    \"index\": %d,\n", idx + 1);
            printf("    \"guid\": \"%s\",\n", guid ?: "");
            printf("    \"chat_identifier\": \"%s\",\n", chatIdent ?: "");
            printf("    \"display_name\": \"%s\",\n",
                   [jsonEscapeString(name) UTF8String]);
            printf("    \"service\": \"%s\",\n", svc ?: "");
            printf("    \"is_group\": %s,\n", style == 43 ? "true" : "false");
            printf("    \"message_count\": %d,\n", msgCount);
            printf("    \"participant_count\": %d,\n", participantCount);
            printf("    \"last_message_date\": \"%s\",\n",
                   date ? [isoDateString(date) UTF8String] : "");
            printf("    \"last_message\": \"%s\"\n",
                   lastMsg ? [jsonEscapeString([NSString stringWithUTF8String:lastMsg]) UTF8String] : "");
            printf("  }");
            idx++;
        }
        printf("\n]\n");
    } else {
        int idx = 0;
        printf("%-4s  %-7s  %-25s  %-6s  %-12s  %s\n",
               "#", "Service", "Name", "Msgs", "Last Active", "Preview");
        printf("────  ───────  ─────────────────────────  ──────  ────────────  ─────────\n");

        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const char *guid = (const char *)sqlite3_column_text(stmt, 1);
            const char *chatIdent = (const char *)sqlite3_column_text(stmt, 2);
            const char *displayName = (const char *)sqlite3_column_text(stmt, 3);
            const char *svc = (const char *)sqlite3_column_text(stmt, 4);
            int style = sqlite3_column_int(stmt, 5);
            int msgCount = sqlite3_column_int(stmt, 6);
            int64_t lastDate = sqlite3_column_int64(stmt, 7);
            const char *lastMsg = (const char *)sqlite3_column_text(stmt, 8);

            int64_t chatRowId = sqlite3_column_int64(stmt, 0);
            NSDate *date = dateFromChatDB(lastDate);
            NSString *name = chatDisplayName(guid, chatIdent, displayName, svc, chatRowId, style);
            NSString *svcShort = nil;
            if (svc) {
                NSString *svcStr = [NSString stringWithUTF8String:svc];
                if ([svcStr isEqualToString:@"iMessage"]) svcShort = @"iMsg";
                else if ([svcStr isEqualToString:@"SMS"]) svcShort = @"SMS";
                else svcShort = svcStr;
            }
            if (style == 43) {
                name = [NSString stringWithFormat:@"[G] %@", name];
            }

            NSString *preview = @"";
            if (lastMsg) {
                preview = [NSString stringWithUTF8String:lastMsg];
                preview = [preview stringByReplacingOccurrencesOfString:@"\n"
                                                            withString:@" "];
                preview = truncStr(preview, 40);
            }

            printf("%-4d  %-7s  %-25s  %-6d  %-12s  %s\n",
                   idx + 1,
                   svcShort ? [svcShort UTF8String] : "?",
                   [truncStr(name, 25) UTF8String],
                   msgCount,
                   [formatMsgDateShort(date) UTF8String],
                   [preview UTF8String]);
            idx++;
        }
        printf("\n%d conversations shown.\n", idx);
    }

    sqlite3_finalize(stmt);
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// msg show — view messages in a conversation
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgShow(const char *chatRef, NSUInteger limit, BOOL jsonOutput,
                NSString *afterStr, NSString *beforeStr, BOOL sortAsc) {
    if (!openMessagesDB()) return 1;

    NSString *chatGUID = resolveChatGUID(chatRef);
    if (!chatGUID) {
        fprintf(stderr, "Chat not found: %s\n", chatRef);
        return 1;
    }

    NSMutableString *sql = [NSMutableString stringWithString:
        @"SELECT m.ROWID, m.guid, msgtext(m.text, m.attributedBody) AS text, m.date, m.is_from_me, "
        @"m.handle_id, m.cache_has_attachments, m.associated_message_type, "
        @"m.associated_message_guid, m.subject, m.date_read, "
        @"m.date_delivered, m.is_read, m.is_sent, m.is_delivered, "
        @"m.date_edited, m.date_retracted, m.item_type, m.group_title, "
        @"m.group_action_type, m.service, m.error, "
        @"m.expressive_send_style_id, m.thread_originator_guid, "
        @"m.reply_to_guid, m.associated_message_emoji, "
        @"h.id as handle_address "
        @"FROM message m "
        @"JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
        @"JOIN chat c ON c.ROWID = cmj.chat_id "
        @"LEFT JOIN handle h ON h.ROWID = m.handle_id "
        @"WHERE c.guid = ? "];

    // Message dates are nanoseconds since 2001; keep far-future dates in range.
    int64_t (^stamp)(NSDate *) = ^int64_t(NSDate *d) {
        double ns = [d timeIntervalSinceReferenceDate] * 1e9;
        if (ns > 9.0e18) return (int64_t)9.0e18;
        if (ns < -9.0e18) return (int64_t)-9.0e18;
        return (int64_t)ns;
    };
    if (afterStr) {
        NSDate *afterDate = parseDateString(afterStr);
        if (!afterDate) { fprintf(stderr, "Error: cannot read the date \"%s\"\n", [afterStr UTF8String]); return 1; }
        [sql appendFormat:@"AND m.date >= %lld ", stamp(afterDate)];
    }
    if (beforeStr) {
        NSDate *beforeDate = parseDateString(beforeStr);
        if (!beforeDate) { fprintf(stderr, "Error: cannot read the date \"%s\"\n", [beforeStr UTF8String]); return 1; }
        [sql appendFormat:@"AND m.date <= %lld ", stamp(beforeDate)];
    }

    [sql appendFormat:@"ORDER BY m.date %s ", sortAsc ? "ASC" : "DESC"];

    if (limit > 0) {
        [sql appendFormat:@"LIMIT %lu", (unsigned long)limit];
    } else {
        [sql appendString:@"LIMIT 50"];
    }

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, [sql UTF8String], -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }

    sqlite3_bind_text(stmt, 1, [chatGUID UTF8String], -1, SQLITE_STATIC);

    // Collect messages (they're in DESC order, we want chronological)
    NSMutableArray *messages = [NSMutableArray array];
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        NSMutableDictionary *msg = [NSMutableDictionary dictionary];

        int64_t rowid = sqlite3_column_int64(stmt, 0);
        const char *guid = (const char *)sqlite3_column_text(stmt, 1);
        const char *text = (const char *)sqlite3_column_text(stmt, 2);
        int64_t date = sqlite3_column_int64(stmt, 3);
        int isFromMe = sqlite3_column_int(stmt, 4);
        // column 5 = handle_id (used for join, not needed directly)
        int hasAttach = sqlite3_column_int(stmt, 6);
        int assocType = sqlite3_column_int(stmt, 7);
        const char *assocGuid = (const char *)sqlite3_column_text(stmt, 8);
        const char *subject = (const char *)sqlite3_column_text(stmt, 9);
        int64_t dateRead = sqlite3_column_int64(stmt, 10);
        int64_t dateDelivered = sqlite3_column_int64(stmt, 11);
        int isRead = sqlite3_column_int(stmt, 12);
        int isSent = sqlite3_column_int(stmt, 13);
        int isDelivered = sqlite3_column_int(stmt, 14);
        int64_t dateEdited = sqlite3_column_int64(stmt, 15);
        int64_t dateRetracted = sqlite3_column_int64(stmt, 16);
        int itemType = sqlite3_column_int(stmt, 17);
        const char *groupTitle = (const char *)sqlite3_column_text(stmt, 18);
        int groupAction = sqlite3_column_int(stmt, 19);
        const char *svc = (const char *)sqlite3_column_text(stmt, 20);
        int error = sqlite3_column_int(stmt, 21);
        const char *effect = (const char *)sqlite3_column_text(stmt, 22);
        const char *threadGuid = (const char *)sqlite3_column_text(stmt, 23);
        const char *replyGuid = (const char *)sqlite3_column_text(stmt, 24);
        const char *emoji = (const char *)sqlite3_column_text(stmt, 25);
        const char *handleAddr = (const char *)sqlite3_column_text(stmt, 26);

        msg[@"rowid"] = @(rowid);
        if (guid) msg[@"guid"] = [NSString stringWithUTF8String:guid];
        if (text) msg[@"text"] = [NSString stringWithUTF8String:text];
        msg[@"date"] = dateFromChatDB(date) ?: [NSNull null];
        msg[@"is_from_me"] = @(isFromMe);
        msg[@"has_attachments"] = @(hasAttach);
        msg[@"associated_message_type"] = @(assocType);
        if (assocGuid) msg[@"associated_message_guid"] = [NSString stringWithUTF8String:assocGuid];
        if (subject) msg[@"subject"] = [NSString stringWithUTF8String:subject];
        msg[@"date_read"] = dateFromChatDB(dateRead) ?: [NSNull null];
        msg[@"date_delivered"] = dateFromChatDB(dateDelivered) ?: [NSNull null];
        msg[@"is_read"] = @(isRead);
        msg[@"is_sent"] = @(isSent);
        msg[@"is_delivered"] = @(isDelivered);
        msg[@"date_edited"] = dateFromChatDB(dateEdited) ?: [NSNull null];
        msg[@"date_retracted"] = dateFromChatDB(dateRetracted) ?: [NSNull null];
        msg[@"item_type"] = @(itemType);
        if (groupTitle) msg[@"group_title"] = [NSString stringWithUTF8String:groupTitle];
        msg[@"group_action_type"] = @(groupAction);
        if (svc) msg[@"service"] = [NSString stringWithUTF8String:svc];
        msg[@"error"] = @(error);
        if (effect) msg[@"effect"] = [NSString stringWithUTF8String:effect];
        if (threadGuid) msg[@"thread_originator_guid"] = [NSString stringWithUTF8String:threadGuid];
        if (replyGuid) msg[@"reply_to_guid"] = [NSString stringWithUTF8String:replyGuid];
        if (emoji) msg[@"associated_emoji"] = [NSString stringWithUTF8String:emoji];
        if (handleAddr) msg[@"sender"] = resolveContactName([NSString stringWithUTF8String:handleAddr]);

        [messages addObject:msg];
    }
    sqlite3_finalize(stmt);

    // When DESC (default), reverse for chronological display
    NSArray *chrono = sortAsc ? messages :
        [[messages reverseObjectEnumerator] allObjects];

    if (jsonOutput) {
        printf("[\n");
        for (NSUInteger i = 0; i < chrono.count; i++) {
            NSDictionary *msg = chrono[i];
            if (i > 0) printf(",\n");
            printf("  {\n");
            printf("    \"guid\": \"%s\",\n",
                   [jsonEscapeString(msg[@"guid"] ?: @"") UTF8String]);
            printf("    \"text\": \"%s\",\n",
                   [jsonEscapeString(msg[@"text"] ?: @"") UTF8String]);
            NSDate *d = msg[@"date"];
            printf("    \"date\": \"%s\",\n",
                   (d && ![d isEqual:[NSNull null]]) ? [isoDateString(d) UTF8String] : "");
            printf("    \"is_from_me\": %s,\n",
                   [msg[@"is_from_me"] boolValue] ? "true" : "false");
            printf("    \"sender\": \"%s\",\n",
                   [jsonEscapeString(msg[@"sender"] ?: @"Me") UTF8String]);
            printf("    \"has_attachments\": %s,\n",
                   [msg[@"has_attachments"] boolValue] ? "true" : "false");
            printf("    \"is_read\": %s,\n",
                   [msg[@"is_read"] boolValue] ? "true" : "false");
            printf("    \"is_delivered\": %s,\n",
                   [msg[@"is_delivered"] boolValue] ? "true" : "false");
            printf("    \"service\": \"%s\",\n",
                   [jsonEscapeString(msg[@"service"] ?: @"") UTF8String]);
            printf("    \"error\": %d,\n", [msg[@"error"] intValue]);
            if (msg[@"subject"])
                printf("    \"subject\": \"%s\",\n",
                       [jsonEscapeString(msg[@"subject"]) UTF8String]);
            if (msg[@"thread_originator_guid"])
                printf("    \"thread_originator_guid\": \"%s\",\n",
                       [jsonEscapeString(msg[@"thread_originator_guid"]) UTF8String]);
            if (msg[@"associated_emoji"])
                printf("    \"associated_emoji\": \"%s\",\n",
                       [jsonEscapeString(msg[@"associated_emoji"]) UTF8String]);
            printf("    \"associated_message_type\": %d\n",
                   [msg[@"associated_message_type"] intValue]);
            printf("  }");
        }
        printf("\n]\n");
    } else {
        printf("Chat: %s  (%lu messages)\n\n",
               [chatGUID UTF8String], (unsigned long)chrono.count);

        for (NSDictionary *msg in chrono) {
            int assocType = [msg[@"associated_message_type"] intValue];
            int itemType = [msg[@"item_type"] intValue];

            // System/group events
            if (itemType == 1) {
                NSString *groupTitle = msg[@"group_title"];
                if (groupTitle) {
                    NSDate *d = msg[@"date"];
                    printf("  --- Group renamed to \"%s\" (%s) ---\n",
                           [groupTitle UTF8String],
                           (d && ![d isEqual:[NSNull null]]) ?
                               [formatMsgDateShort(d) UTF8String] : "");
                }
                continue;
            }
            if (itemType == 3) {
                printf("  --- Participant change ---\n");
                continue;
            }

            // Tapback/reaction
            if (assocType >= 2000 && assocType < 4000) {
                NSString *reactEmoji = msg[@"associated_emoji"];
                NSString *sender = [msg[@"is_from_me"] boolValue] ?
                    @"You" : (msg[@"sender"] ?: @"?");
                const char *tapback = "";
                switch (assocType) {
                    case 2000: tapback = "♥️"; break;  // love
                    case 2001: tapback = "👍"; break;  // like
                    case 2002: tapback = "👎"; break;  // dislike
                    case 2003: tapback = "😂"; break;  // laugh
                    case 2004: tapback = "‼️"; break;  // emphasize
                    case 2005: tapback = "❓"; break;  // question
                    case 3000: tapback = "-♥️"; break; // remove love
                    case 3001: tapback = "-👍"; break;
                    case 3002: tapback = "-👎"; break;
                    case 3003: tapback = "-😂"; break;
                    case 3004: tapback = "-‼️"; break;
                    case 3005: tapback = "-❓"; break;
                    default: break;
                }
                if (reactEmoji) {
                    printf("  %s reacted %s\n",
                           [sender UTF8String],
                           [reactEmoji UTF8String]);
                } else if (strlen(tapback) > 0) {
                    printf("  %s reacted %s\n", [sender UTF8String], tapback);
                }
                continue;
            }

            // Regular message
            BOOL fromMe = [msg[@"is_from_me"] boolValue];
            NSDate *d = msg[@"date"];
            NSString *text = displayMsgText(msg[@"text"], [msg[@"has_attachments"] boolValue], [msg[@"rowid"] longLongValue]);
            NSString *sender = fromMe ? @"You" : (msg[@"sender"] ?: @"?");
            BOOL hasAttach = [msg[@"has_attachments"] boolValue];

            // Retracted
            if (msg[@"date_retracted"] && ![msg[@"date_retracted"] isEqual:[NSNull null]]) {
                printf("  [%s] %s: (unsent)\n",
                       (d && ![d isEqual:[NSNull null]]) ?
                           [formatMsgDateShort(d) UTF8String] : "",
                       [sender UTF8String]);
                continue;
            }

            // Edited indicator
            BOOL edited = msg[@"date_edited"] && ![msg[@"date_edited"] isEqual:[NSNull null]];

            {
                NSString *suffix = [NSString stringWithFormat:@"%s%s",
                    hasAttach ? " 📎" : "", edited ? " (edited)" : ""];
                NSString *body = [text stringByAppendingString:suffix];
                NSString *prefix = [NSString stringWithFormat:@"  [%s] %s: ",
                    (d && ![d isEqual:[NSNull null]]) ?
                        [formatMsgDateShort(d) UTF8String] : "",
                    [sender UTF8String]];
                printHanging([prefix UTF8String], [body UTF8String]);
            }
        }
        printf("\n");
    }
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// msg context — show messages around a specific message in its conversation
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgContext(const char *msgGuid, NSUInteger context, BOOL jsonOutput,
                   const char *direction) {
    if (!openMessagesDB()) return 1;

    if (!context) context = 10;

    // 1. Find the target message's ROWID and its chat
    //    Accepts full GUID or partial (prefix match, min 8 chars)
    NSString *guidStr = [NSString stringWithUTF8String:msgGuid];
    const char *lookupSql;
    if ([guidStr length] < 36) {
        // Partial GUID — prefix match
        lookupSql =
            "SELECT m.ROWID, m.date, c.guid as chat_guid, c.chat_identifier, "
            "c.display_name, c.service_name, c.ROWID as chat_rowid, c.style as chat_style "
            "FROM message m "
            "JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
            "JOIN chat c ON c.ROWID = cmj.chat_id "
            "WHERE m.guid LIKE ? LIMIT 1";
    } else {
        lookupSql =
            "SELECT m.ROWID, m.date, c.guid as chat_guid, c.chat_identifier, "
            "c.display_name, c.service_name, c.ROWID as chat_rowid, c.style as chat_style "
            "FROM message m "
            "JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
            "JOIN chat c ON c.ROWID = cmj.chat_id "
            "WHERE m.guid = ?";
    }

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, lookupSql, -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }
    if ([guidStr length] < 36) {
        NSString *pattern = [NSString stringWithFormat:@"%@%%", guidStr];
        sqlite3_bind_text(stmt, 1, [pattern UTF8String], -1, SQLITE_STATIC);
    } else {
        sqlite3_bind_text(stmt, 1, msgGuid, -1, SQLITE_STATIC);
    }

    if (sqlite3_step(stmt) != SQLITE_ROW) {
        fprintf(stderr, "Message not found: %s\n", msgGuid);
        sqlite3_finalize(stmt);
        return 1;
    }

    int64_t targetRowid = sqlite3_column_int64(stmt, 0);
    int64_t targetDate = sqlite3_column_int64(stmt, 1);
    NSString *chatGuid = [NSString stringWithUTF8String:
        (const char *)sqlite3_column_text(stmt, 2)];
    const char *_chatIdent = (const char *)sqlite3_column_text(stmt, 3);
    const char *_displayName = (const char *)sqlite3_column_text(stmt, 4);
    const char *_svc = (const char *)sqlite3_column_text(stmt, 5);
    int64_t _chatRowId = sqlite3_column_int64(stmt, 6);
    int _style = sqlite3_column_int(stmt, 7);
    NSString *chatName = chatDisplayName([chatGuid UTF8String], _chatIdent, _displayName,
                                         _svc, _chatRowId, _style);
    sqlite3_finalize(stmt);

    // 2. Build query based on direction
    //    "before" = older messages, "after" = newer messages, default = both
    NSString *sql;
    BOOL showBefore = !direction || strcmp(direction, "before") == 0;
    BOOL showAfter = !direction || strcmp(direction, "after") == 0;

    if (direction && strcmp(direction, "before") == 0) {
        // Only older messages
        sql = [NSString stringWithFormat:
            @"SELECT m.ROWID, m.guid, msgtext(m.text, m.attributedBody) AS text, m.date, m.is_from_me, "
            @"m.cache_has_attachments, m.associated_message_type, "
            @"m.date_edited, m.date_retracted, m.item_type, "
            @"m.group_title, m.associated_message_emoji, "
            @"h.id as handle_address "
            @"FROM message m "
            @"JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
            @"JOIN chat c ON c.ROWID = cmj.chat_id "
            @"LEFT JOIN handle h ON h.ROWID = m.handle_id "
            @"WHERE c.guid = ? AND m.date < %lld "
            @"ORDER BY m.date DESC LIMIT %lu",
            targetDate, (unsigned long)context];
    } else if (direction && strcmp(direction, "after") == 0) {
        // Only newer messages
        sql = [NSString stringWithFormat:
            @"SELECT m.ROWID, m.guid, msgtext(m.text, m.attributedBody) AS text, m.date, m.is_from_me, "
            @"m.cache_has_attachments, m.associated_message_type, "
            @"m.date_edited, m.date_retracted, m.item_type, "
            @"m.group_title, m.associated_message_emoji, "
            @"h.id as handle_address "
            @"FROM message m "
            @"JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
            @"JOIN chat c ON c.ROWID = cmj.chat_id "
            @"LEFT JOIN handle h ON h.ROWID = m.handle_id "
            @"WHERE c.guid = ? AND m.date > %lld "
            @"ORDER BY m.date ASC LIMIT %lu",
            targetDate, (unsigned long)context];
    } else {
        // Both directions — union of before + target + after
        sql = [NSString stringWithFormat:
            @"SELECT * FROM ("
            @"  SELECT m.ROWID, m.guid, msgtext(m.text, m.attributedBody) AS text, m.date, m.is_from_me, "
            @"  m.cache_has_attachments, m.associated_message_type, "
            @"  m.date_edited, m.date_retracted, m.item_type, "
            @"  m.group_title, m.associated_message_emoji, "
            @"  h.id as handle_address "
            @"  FROM message m "
            @"  JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
            @"  JOIN chat c ON c.ROWID = cmj.chat_id "
            @"  LEFT JOIN handle h ON h.ROWID = m.handle_id "
            @"  WHERE c.guid = ? AND m.date <= %lld "
            @"  ORDER BY m.date DESC LIMIT %lu"
            @") "
            @"UNION ALL "
            @"SELECT * FROM ("
            @"  SELECT m.ROWID, m.guid, msgtext(m.text, m.attributedBody) AS text, m.date, m.is_from_me, "
            @"  m.cache_has_attachments, m.associated_message_type, "
            @"  m.date_edited, m.date_retracted, m.item_type, "
            @"  m.group_title, m.associated_message_emoji, "
            @"  h.id as handle_address "
            @"  FROM message m "
            @"  JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
            @"  JOIN chat c ON c.ROWID = cmj.chat_id "
            @"  LEFT JOIN handle h ON h.ROWID = m.handle_id "
            @"  WHERE c.guid = ? AND m.date > %lld "
            @"  ORDER BY m.date ASC LIMIT %lu"
            @") ORDER BY date ASC",
            targetDate, (unsigned long)(context + 1),
            targetDate, (unsigned long)context];
    }

    if (sqlite3_prepare_v2(g_msgDB, [sql UTF8String], -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }

    // Bind chat_guid — once for single-direction, twice for both
    sqlite3_bind_text(stmt, 1, [chatGuid UTF8String], -1, SQLITE_STATIC);
    if (!direction) {
        sqlite3_bind_text(stmt, 2, [chatGuid UTF8String], -1, SQLITE_STATIC);
    }

    // Collect results
    NSMutableArray *rows = [NSMutableArray array];
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        NSMutableDictionary *r = [NSMutableDictionary dictionary];
        int64_t rowid = sqlite3_column_int64(stmt, 0);
        const char *guid = (const char *)sqlite3_column_text(stmt, 1);
        const char *text = (const char *)sqlite3_column_text(stmt, 2);
        int64_t date = sqlite3_column_int64(stmt, 3);
        int isFromMe = sqlite3_column_int(stmt, 4);
        int hasAttach = sqlite3_column_int(stmt, 5);
        int assocType = sqlite3_column_int(stmt, 6);
        int64_t dateEdited = sqlite3_column_int64(stmt, 7);
        int64_t dateRetracted = sqlite3_column_int64(stmt, 8);
        int itemType = sqlite3_column_int(stmt, 9);
        const char *groupTitle = (const char *)sqlite3_column_text(stmt, 10);
        const char *emoji = (const char *)sqlite3_column_text(stmt, 11);
        const char *handle = (const char *)sqlite3_column_text(stmt, 12);

        r[@"rowid"] = @(rowid);
        if (guid) r[@"guid"] = [NSString stringWithUTF8String:guid];
        if (text) r[@"text"] = [NSString stringWithUTF8String:text];
        r[@"date"] = dateFromChatDB(date) ?: [NSNull null];
        r[@"is_from_me"] = @(isFromMe);
        r[@"has_attachments"] = @(hasAttach);
        r[@"associated_message_type"] = @(assocType);
        r[@"date_edited"] = dateFromChatDB(dateEdited) ?: [NSNull null];
        r[@"date_retracted"] = dateFromChatDB(dateRetracted) ?: [NSNull null];
        r[@"item_type"] = @(itemType);
        if (groupTitle) r[@"group_title"] = [NSString stringWithUTF8String:groupTitle];
        if (emoji) r[@"associated_emoji"] = [NSString stringWithUTF8String:emoji];
        if (handle) r[@"sender"] = [NSString stringWithUTF8String:handle];
        r[@"is_target"] = @(rowid == targetRowid);

        [rows addObject:r];
    }
    sqlite3_finalize(stmt);

    // Sort by date for display (before-only results come in DESC)
    if (direction && strcmp(direction, "before") == 0) {
        rows = [[[[rows reverseObjectEnumerator] allObjects] mutableCopy] mutableCopy];
    }

    if (jsonOutput) {
        printf("{\n");
        printf("  \"chat\": \"%s\",\n", [jsonEscapeString(chatGuid) UTF8String]);
        printf("  \"chat_name\": \"%s\",\n", [jsonEscapeString(chatName) UTF8String]);
        printf("  \"target_guid\": \"%s\",\n", msgGuid);
        printf("  \"messages\": [\n");
        for (NSUInteger i = 0; i < rows.count; i++) {
            NSDictionary *r = rows[i];
            if (i > 0) printf(",\n");
            NSDate *d = r[@"date"];
            printf("    {\n");
            printf("      \"guid\": \"%s\",\n",
                   [jsonEscapeString(r[@"guid"] ?: @"") UTF8String]);
            printf("      \"text\": \"%s\",\n",
                   [jsonEscapeString(r[@"text"] ?: @"") UTF8String]);
            printf("      \"date\": \"%s\",\n",
                   (d && ![d isEqual:[NSNull null]]) ? [isoDateString(d) UTF8String] : "");
            printf("      \"is_from_me\": %s,\n",
                   [r[@"is_from_me"] boolValue] ? "true" : "false");
            printf("      \"sender\": \"%s\",\n",
                   [jsonEscapeString(r[@"sender"] ?: @"Me") UTF8String]);
            printf("      \"is_target\": %s\n",
                   [r[@"is_target"] boolValue] ? "true" : "false");
            printf("    }");
        }
        printf("\n  ]\n");
        printf("}\n");
    } else {
        printf("Chat: %s\n", [chatName UTF8String]);
        if (showBefore && rows.count > 0) {
            NSDictionary *first = rows[0];
            printf("  ↑ use --before for older messages (guid: %s)\n",
                   [first[@"guid"] UTF8String]);
        }
        printf("\n");

        for (NSDictionary *r in rows) {
            BOOL isTarget = [r[@"is_target"] boolValue];
            int assocType = [r[@"associated_message_type"] intValue];
            int itemType = [r[@"item_type"] intValue];

            // Skip system/group events for brevity
            if (itemType == 1 || itemType == 3) continue;

            // Skip tapbacks
            if (assocType >= 2000 && assocType < 4000) continue;

            BOOL fromMe = [r[@"is_from_me"] boolValue];
            NSDate *d = r[@"date"];
            NSString *text = displayMsgText(r[@"text"], [r[@"has_attachments"] boolValue], [r[@"rowid"] longLongValue]);
            NSString *sender = fromMe ? @"You" : (r[@"sender"] ?: @"?");
            BOOL hasAttach = [r[@"has_attachments"] boolValue];
            BOOL retracted = r[@"date_retracted"] && ![r[@"date_retracted"] isEqual:[NSNull null]];
            BOOL edited = r[@"date_edited"] && ![r[@"date_edited"] isEqual:[NSNull null]];

            if (retracted) text = @"(unsent)";

            {
                NSString *suffix = [NSString stringWithFormat:@"%s%s",
                    hasAttach ? " 📎" : "", edited ? " (edited)" : ""];
                NSString *body = [text stringByAppendingString:suffix];
                NSString *prefix = [NSString stringWithFormat:@"%s  [%s] %s: ",
                    isTarget ? ">>>" : "   ",
                    (d && ![d isEqual:[NSNull null]]) ?
                        [formatMsgDateShort(d) UTF8String] : "",
                    [sender UTF8String]];
                printHanging([prefix UTF8String], [body UTF8String]);
            }
        }

        printf("\n");
        if (showAfter && rows.count > 0) {
            NSDictionary *last = rows[rows.count - 1];
            printf("  ↓ use --after for newer messages (guid: %s)\n",
                   [last[@"guid"] UTF8String]);
        }
    }
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// msg search — search messages
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgSearch(NSString *query, NSUInteger limit, BOOL jsonOutput,
                  BOOL sortAsc, BOOL fzfOutput) {
    if (!openMessagesDB()) return 1;

    NSString *sql = [NSString stringWithFormat:
        @"SELECT m.ROWID, m.guid, msgtext(m.text, m.attributedBody) AS text, m.date, m.is_from_me, "
        @"m.cache_has_attachments, h.id as handle_address, c.guid as chat_guid, "
        @"c.chat_identifier, c.display_name, c.service_name, "
        @"c.ROWID as chat_rowid, c.style as chat_style "
        @"FROM message m "
        @"JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
        @"JOIN chat c ON c.ROWID = cmj.chat_id "
        @"LEFT JOIN handle h ON h.ROWID = m.handle_id "
        @"WHERE msgtext(m.text, m.attributedBody) LIKE ? "
        @"ORDER BY m.date %@ "
        @"LIMIT ?", sortAsc ? @"ASC" : @"DESC"];

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, [sql UTF8String], -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }

    NSString *pattern = [NSString stringWithFormat:@"%%%@%%", query];
    sqlite3_bind_text(stmt, 1, [pattern UTF8String], -1, SQLITE_STATIC);
    sqlite3_bind_int(stmt, 2, limit > 0 ? (int)limit : 50);

    if (fzfOutput) {
        // Tab-delimited: GUID<tab>display line
        // Pipe to fzf, then: cut -f1 to get the GUID
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            int64_t rowid = sqlite3_column_int64(stmt, 0);
            const char *guid = (const char *)sqlite3_column_text(stmt, 1);
            const char *text = (const char *)sqlite3_column_text(stmt, 2);
            int64_t date = sqlite3_column_int64(stmt, 3);
            int isFromMe = sqlite3_column_int(stmt, 4);
            int hasAttach = sqlite3_column_int(stmt, 5);
            const char *handle = (const char *)sqlite3_column_text(stmt, 6);
            const char *chatGuid = (const char *)sqlite3_column_text(stmt, 7);
            const char *chatIdent = (const char *)sqlite3_column_text(stmt, 8);
            const char *displayName = (const char *)sqlite3_column_text(stmt, 9);
            const char *svcName = (const char *)sqlite3_column_text(stmt, 10);
            int64_t chatRowId = sqlite3_column_int64(stmt, 11);
            int chatStyle = sqlite3_column_int(stmt, 12);

            NSDate *d = dateFromChatDB(date);
            NSString *sender = isFromMe ? @"You" :
                (handle ? resolveContactName([NSString stringWithUTF8String:handle]) : @"?");
            NSString *chatName = chatDisplayName(chatGuid, chatIdent, displayName,
                                                 svcName, chatRowId, chatStyle);
            NSString *msgText = displayMsgText(text ?
                [NSString stringWithUTF8String:text] : nil, hasAttach, rowid);
            if (msgText.length == 0) msgText = @"(no text)";
            msgText = [msgText stringByReplacingOccurrencesOfString:@"\n"
                                                        withString:@" "];
            msgText = truncStr(msgText, 80);

            printf("%s\t[%s] %s → %s: %s\n",
                   guid ?: "",
                   [formatMsgDateShort(d) UTF8String],
                   [truncStr(chatName, 20) UTF8String],
                   [truncStr(sender, 15) UTF8String],
                   [msgText UTF8String]);
        }
        sqlite3_finalize(stmt);
        return 0;
    }

    if (jsonOutput) {
        printf("[\n");
        int idx = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            if (idx > 0) printf(",\n");
            int64_t rowid = sqlite3_column_int64(stmt, 0);
            const char *guid = (const char *)sqlite3_column_text(stmt, 1);
            const char *text = (const char *)sqlite3_column_text(stmt, 2);
            int64_t date = sqlite3_column_int64(stmt, 3);
            int isFromMe = sqlite3_column_int(stmt, 4);
            int hasAttach = sqlite3_column_int(stmt, 5);
            const char *handle = (const char *)sqlite3_column_text(stmt, 6);
            const char *chatGuid = (const char *)sqlite3_column_text(stmt, 7);
            const char *chatIdent = (const char *)sqlite3_column_text(stmt, 8);
            const char *displayName = (const char *)sqlite3_column_text(stmt, 9);
            const char *svcName = (const char *)sqlite3_column_text(stmt, 10);
            int64_t chatRowId = sqlite3_column_int64(stmt, 11);
            int chatStyle = sqlite3_column_int(stmt, 12);

            NSDate *d = dateFromChatDB(date);
            NSString *msgText = displayMsgText(text ?
                [NSString stringWithUTF8String:text] : nil, hasAttach, rowid);
            NSString *senderName = isFromMe ? @"Me" :
                (handle ? resolveContactName([NSString stringWithUTF8String:handle]) : @"?");
            NSString *chatNameStr = chatDisplayName(chatGuid, chatIdent, displayName,
                                                    svcName, chatRowId, chatStyle);

            printf("  {\n");
            printf("    \"guid\": \"%s\",\n", guid ?: "");
            printf("    \"text\": \"%s\",\n",
                   [jsonEscapeString(msgText) UTF8String]);
            printf("    \"date\": \"%s\",\n",
                   d ? [isoDateString(d) UTF8String] : "");
            printf("    \"is_from_me\": %s,\n", isFromMe ? "true" : "false");
            printf("    \"sender\": \"%s\",\n",
                   [jsonEscapeString(senderName) UTF8String]);
            printf("    \"chat_guid\": \"%s\",\n", chatGuid ?: "");
            printf("    \"chat_name\": \"%s\"\n",
                   [jsonEscapeString(chatNameStr) UTF8String]);
            printf("  }");
            idx++;
        }
        printf("\n]\n");
    } else {
        int idx = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            int64_t rowid = sqlite3_column_int64(stmt, 0);
            const char *guid = (const char *)sqlite3_column_text(stmt, 1);
            const char *text = (const char *)sqlite3_column_text(stmt, 2);
            int64_t date = sqlite3_column_int64(stmt, 3);
            int isFromMe = sqlite3_column_int(stmt, 4);
            int hasAttach = sqlite3_column_int(stmt, 5);
            const char *handle = (const char *)sqlite3_column_text(stmt, 6);
            const char *chatGuid = (const char *)sqlite3_column_text(stmt, 7);
            const char *chatIdent = (const char *)sqlite3_column_text(stmt, 8);
            const char *displayName = (const char *)sqlite3_column_text(stmt, 9);
            const char *svcName = (const char *)sqlite3_column_text(stmt, 10);
            int64_t chatRowId = sqlite3_column_int64(stmt, 11);
            int chatStyle = sqlite3_column_int(stmt, 12);

            NSDate *d = dateFromChatDB(date);
            NSString *sender = isFromMe ? @"You" :
                (handle ? resolveContactName([NSString stringWithUTF8String:handle]) : @"?");
            NSString *chatName = chatDisplayName(chatGuid, chatIdent, displayName,
                                                 svcName, chatRowId, chatStyle);
            NSString *msgText = displayMsgText(text ?
                [NSString stringWithUTF8String:text] : nil, hasAttach, rowid);
            if (msgText.length == 0) msgText = @"(no text)";
            msgText = [msgText stringByReplacingOccurrencesOfString:@"\n"
                                                        withString:@" "];
            msgText = truncStr(msgText, 60);

            printf("[%s] %s → %s: %s\n  guid: %s\n",
                   [formatMsgDateShort(d) UTF8String],
                   [truncStr(chatName, 20) UTF8String],
                   [truncStr(sender, 15) UTF8String],
                   [msgText UTF8String],
                   guid ?: "");
            idx++;
        }
        if (idx == 0) {
            printf("No messages found matching \"%s\"\n",
                   [query UTF8String]);
        } else {
            printf("\n%d messages found.\n", idx);
        }
    }

    sqlite3_finalize(stmt);
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// msg count — message statistics
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgCount(const char *chatRef, BOOL jsonOutput) {
    if (!openMessagesDB()) return 1;

    if (chatRef) {
        // Count for a specific chat
        NSString *chatGUID = resolveChatGUID(chatRef);
        if (!chatGUID) {
            fprintf(stderr, "Chat not found: %s\n", chatRef);
            return 1;
        }

        const char *sql =
            "SELECT "
            "(SELECT COUNT(*) FROM message m "
            " JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
            " JOIN chat c ON c.ROWID = cmj.chat_id WHERE c.guid = ?1), "
            "(SELECT COUNT(*) FROM message m "
            " JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
            " JOIN chat c ON c.ROWID = cmj.chat_id "
            " WHERE c.guid = ?1 AND m.is_from_me = 1), "
            "(SELECT COUNT(*) FROM message m "
            " JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
            " JOIN chat c ON c.ROWID = cmj.chat_id "
            " WHERE c.guid = ?1 AND m.cache_has_attachments = 1)";

        sqlite3_stmt *stmt;
        if (sqlite3_prepare_v2(g_msgDB, sql, -1, &stmt, NULL) != SQLITE_OK) {
            fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
            return 1;
        }
        sqlite3_bind_text(stmt, 1, [chatGUID UTF8String], -1, SQLITE_STATIC);

        if (sqlite3_step(stmt) == SQLITE_ROW) {
            int total = sqlite3_column_int(stmt, 0);
            int fromMe = sqlite3_column_int(stmt, 1);
            int withAttach = sqlite3_column_int(stmt, 2);

            if (jsonOutput) {
                printf("{\n");
                printf("  \"chat\": \"%s\",\n", [chatGUID UTF8String]);
                printf("  \"total\": %d,\n", total);
                printf("  \"from_me\": %d,\n", fromMe);
                printf("  \"from_them\": %d,\n", total - fromMe);
                printf("  \"with_attachments\": %d\n", withAttach);
                printf("}\n");
            } else {
                printf("Chat: %s\n", [chatGUID UTF8String]);
                printf("  Total messages:     %d\n", total);
                printf("  From me:            %d\n", fromMe);
                printf("  From them:          %d\n", total - fromMe);
                printf("  With attachments:   %d\n", withAttach);
            }
        }
        sqlite3_finalize(stmt);
    } else {
        // Global statistics
        const char *sql =
            "SELECT "
            "(SELECT COUNT(*) FROM message), "
            "(SELECT COUNT(*) FROM chat), "
            "(SELECT COUNT(*) FROM handle), "
            "(SELECT COUNT(*) FROM attachment), "
            "(SELECT COUNT(*) FROM message WHERE is_from_me = 1), "
            "(SELECT COUNT(*) FROM message WHERE is_from_me = 0), "
            "(SELECT COUNT(*) FROM chat WHERE service_name = 'iMessage'), "
            "(SELECT COUNT(*) FROM chat WHERE service_name = 'SMS')";

        sqlite3_stmt *stmt;
        if (sqlite3_prepare_v2(g_msgDB, sql, -1, &stmt, NULL) != SQLITE_OK) {
            fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
            return 1;
        }

        if (sqlite3_step(stmt) == SQLITE_ROW) {
            int msgs = sqlite3_column_int(stmt, 0);
            int chats = sqlite3_column_int(stmt, 1);
            int handles = sqlite3_column_int(stmt, 2);
            int attachments = sqlite3_column_int(stmt, 3);
            int fromMe = sqlite3_column_int(stmt, 4);
            int fromOthers = sqlite3_column_int(stmt, 5);
            int iMsgChats = sqlite3_column_int(stmt, 6);
            int smsChats = sqlite3_column_int(stmt, 7);

            if (jsonOutput) {
                printf("{\n");
                printf("  \"messages\": %d,\n", msgs);
                printf("  \"chats\": %d,\n", chats);
                printf("  \"handles\": %d,\n", handles);
                printf("  \"attachments\": %d,\n", attachments);
                printf("  \"sent\": %d,\n", fromMe);
                printf("  \"received\": %d,\n", fromOthers);
                printf("  \"imessage_chats\": %d,\n", iMsgChats);
                printf("  \"sms_chats\": %d\n", smsChats);
                printf("}\n");
            } else {
                printf("Messages database statistics:\n");
                printf("  Total messages:     %d\n", msgs);
                printf("  Sent:               %d\n", fromMe);
                printf("  Received:           %d\n", fromOthers);
                printf("  Conversations:      %d\n", chats);
                printf("    iMessage:         %d\n", iMsgChats);
                printf("    SMS:              %d\n", smsChats);
                printf("  Contacts:           %d\n", handles);
                printf("  Attachments:        %d\n", attachments);
            }
        }
        sqlite3_finalize(stmt);
    }
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// msg contacts — list handles/contacts
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgContacts(NSUInteger limit, BOOL jsonOutput, NSString *service) {
    if (!openMessagesDB()) return 1;

    NSMutableString *sql = [NSMutableString stringWithString:
        @"SELECT h.ROWID, h.id, h.service, h.country, "
        @"(SELECT COUNT(*) FROM message m WHERE m.handle_id = h.ROWID) as msg_count, "
        @"(SELECT MAX(m2.date) FROM message m2 WHERE m2.handle_id = h.ROWID) as last_date "
        @"FROM handle h "];

    if (service) {
        [sql appendFormat:@"WHERE h.service = '%@' "
         @"AND (SELECT COUNT(*) FROM message m WHERE m.handle_id = h.ROWID) > 0 ",
         service];
    } else {
        [sql appendString:@"WHERE (SELECT COUNT(*) FROM message m WHERE m.handle_id = h.ROWID) > 0 "];
    }
    [sql appendString:@"ORDER BY last_date DESC "];

    if (limit > 0) {
        [sql appendFormat:@"LIMIT %lu", (unsigned long)limit];
    } else {
        [sql appendString:@"LIMIT 100"];
    }

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, [sql UTF8String], -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }

    if (jsonOutput) {
        printf("[\n");
        int idx = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            if (idx > 0) printf(",\n");
            int64_t rowid = sqlite3_column_int64(stmt, 0);
            const char *addr = (const char *)sqlite3_column_text(stmt, 1);
            const char *svc = (const char *)sqlite3_column_text(stmt, 2);
            const char *country = (const char *)sqlite3_column_text(stmt, 3);
            int msgCount = sqlite3_column_int(stmt, 4);
            int64_t lastDate = sqlite3_column_int64(stmt, 5);

            NSDate *d = dateFromChatDB(lastDate);

            NSString *addrStr = addr ? [NSString stringWithUTF8String:addr] : @"";
            NSString *resolvedName = resolveContactName(addrStr);
            printf("  {\n");
            printf("    \"id\": %lld,\n", rowid);
            printf("    \"address\": \"%s\",\n", addr ?: "");
            printf("    \"name\": \"%s\",\n", [jsonEscapeString(resolvedName) UTF8String]);
            printf("    \"service\": \"%s\",\n", svc ?: "");
            printf("    \"country\": \"%s\",\n", country ?: "");
            printf("    \"message_count\": %d,\n", msgCount);
            printf("    \"last_message_date\": \"%s\"\n",
                   d ? [isoDateString(d) UTF8String] : "");
            printf("  }");
            idx++;
        }
        printf("\n]\n");
    } else {
        printf("%-4s  %-7s  %-25s  %-30s  %-6s  %s\n",
               "#", "Service", "Name", "Address", "Msgs", "Last Active");
        printf("────  ───────  ─────────────────────────  ──────────────────────────────  ──────  ────────────\n");

        int idx = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const char *addr = (const char *)sqlite3_column_text(stmt, 1);
            const char *svc = (const char *)sqlite3_column_text(stmt, 2);
            int msgCount = sqlite3_column_int(stmt, 4);
            int64_t lastDate = sqlite3_column_int64(stmt, 5);

            NSDate *d = dateFromChatDB(lastDate);
            NSString *addrStr = addr ? [NSString stringWithUTF8String:addr] : @"?";
            NSString *resolvedName = resolveContactName(addrStr);

            printf("%-4d  %-7s  %-25s  %-30s  %-6d  %s\n",
                   idx + 1,
                   svc ?: "?",
                   [truncStr(resolvedName, 25) UTF8String],
                   [truncStr(addrStr, 30) UTF8String],
                   msgCount,
                   [formatMsgDateShort(d) UTF8String]);
            idx++;
        }
        printf("\n%d contacts shown.\n", idx);
    }

    sqlite3_finalize(stmt);
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// msg info — chat details
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgInfo(const char *chatRef, BOOL jsonOutput) {
    if (!openMessagesDB()) return 1;

    NSString *chatGUID = resolveChatGUID(chatRef);
    if (!chatGUID) {
        fprintf(stderr, "Chat not found: %s\n", chatRef);
        return 1;
    }

    // Get chat details
    const char *sql =
        "SELECT c.ROWID, c.guid, c.chat_identifier, c.display_name, "
        "c.service_name, c.style, c.is_archived, c.last_read_message_timestamp, "
        "(SELECT COUNT(*) FROM chat_message_join WHERE chat_id = c.ROWID), "
        "(SELECT MIN(m.date) FROM message m "
        " JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
        " WHERE cmj.chat_id = c.ROWID), "
        "(SELECT MAX(m.date) FROM message m "
        " JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
        " WHERE cmj.chat_id = c.ROWID), "
        "(SELECT COUNT(*) FROM message m "
        " JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
        " WHERE cmj.chat_id = c.ROWID AND m.cache_has_attachments = 1) "
        "FROM chat c WHERE c.guid = ?";

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, sql, -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }
    sqlite3_bind_text(stmt, 1, [chatGUID UTF8String], -1, SQLITE_STATIC);

    if (sqlite3_step(stmt) != SQLITE_ROW) {
        fprintf(stderr, "Chat not found: %s\n", chatRef);
        sqlite3_finalize(stmt);
        return 1;
    }

    int64_t rowid = sqlite3_column_int64(stmt, 0);
    const char *_guid = (const char *)sqlite3_column_text(stmt, 1);
    const char *_chatIdent = (const char *)sqlite3_column_text(stmt, 2);
    const char *_displayName = (const char *)sqlite3_column_text(stmt, 3);
    const char *_svc = (const char *)sqlite3_column_text(stmt, 4);
    int style = sqlite3_column_int(stmt, 5);
    int isArchived = sqlite3_column_int(stmt, 6);
    int msgCount = sqlite3_column_int(stmt, 8);
    int64_t firstDate = sqlite3_column_int64(stmt, 9);
    int64_t lastDate = sqlite3_column_int64(stmt, 10);
    int attachCount = sqlite3_column_int(stmt, 11);

    // Copy strings before finalize invalidates them
    NSString *guidStr = _guid ? [NSString stringWithUTF8String:_guid] : @"";
    NSString *chatIdentStr = _chatIdent ? [NSString stringWithUTF8String:_chatIdent] : @"";
    NSString *displayNameStr = _displayName ? [NSString stringWithUTF8String:_displayName] : @"";
    NSString *svcStr = _svc ? [NSString stringWithUTF8String:_svc] : @"";

    NSDate *first = dateFromChatDB(firstDate);
    NSDate *last = dateFromChatDB(lastDate);
    BOOL isGroup = (style == 43);

    sqlite3_finalize(stmt);

    // Get participants
    NSMutableArray *participants = [NSMutableArray array];
    sql = "SELECT h.id, h.service FROM handle h "
          "JOIN chat_handle_join chj ON chj.handle_id = h.ROWID "
          "WHERE chj.chat_id = ?";
    if (sqlite3_prepare_v2(g_msgDB, sql, -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_int64(stmt, 1, rowid);
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const char *addr = (const char *)sqlite3_column_text(stmt, 0);
            const char *psvc = (const char *)sqlite3_column_text(stmt, 1);
            if (addr) {
                NSString *addrStr = [NSString stringWithUTF8String:addr];
                [participants addObject:@{
                    @"address": addrStr,
                    @"name": resolveContactName(addrStr),
                    @"service": psvc ? [NSString stringWithUTF8String:psvc] : @""
                }];
            }
        }
        sqlite3_finalize(stmt);
    }

    NSString *name = chatDisplayName([guidStr UTF8String],
                                     [chatIdentStr UTF8String],
                                     [displayNameStr UTF8String],
                                     [svcStr UTF8String],
                                     rowid, style);

    if (jsonOutput) {
        printf("{\n");
        printf("  \"guid\": \"%s\",\n", [jsonEscapeString(guidStr) UTF8String]);
        printf("  \"chat_identifier\": \"%s\",\n", [jsonEscapeString(chatIdentStr) UTF8String]);
        printf("  \"display_name\": \"%s\",\n",
               [jsonEscapeString(name) UTF8String]);
        printf("  \"service\": \"%s\",\n", [svcStr UTF8String]);
        printf("  \"is_group\": %s,\n", isGroup ? "true" : "false");
        printf("  \"is_archived\": %s,\n", isArchived ? "true" : "false");
        printf("  \"message_count\": %d,\n", msgCount);
        printf("  \"attachment_count\": %d,\n", attachCount);
        printf("  \"first_message\": \"%s\",\n",
               first ? [isoDateString(first) UTF8String] : "");
        printf("  \"last_message\": \"%s\",\n",
               last ? [isoDateString(last) UTF8String] : "");
        printf("  \"participants\": [\n");
        for (NSUInteger i = 0; i < participants.count; i++) {
            NSDictionary *p = participants[i];
            printf("    {\"address\": \"%s\", \"name\": \"%s\", \"service\": \"%s\"}%s\n",
                   [jsonEscapeString(p[@"address"]) UTF8String],
                   [jsonEscapeString(p[@"name"]) UTF8String],
                   [p[@"service"] UTF8String],
                   (i < participants.count - 1) ? "," : "");
        }
        printf("  ]\n");
        printf("}\n");
    } else {
        printf("Chat: %s\n", [name UTF8String]);
        printf("  GUID:              %s\n", [guidStr UTF8String]);
        printf("  Service:           %s\n", [svcStr UTF8String]);
        printf("  Type:              %s\n", isGroup ? "Group" : "Direct");
        printf("  Archived:          %s\n", isArchived ? "Yes" : "No");
        printf("  Messages:          %d\n", msgCount);
        printf("  Attachments:       %d\n", attachCount);
        printf("  First message:     %s\n",
               first ? [formatMsgDate(first) UTF8String] : "N/A");
        printf("  Last message:      %s\n",
               last ? [formatMsgDate(last) UTF8String] : "N/A");
        printf("  Participants:      %lu\n", (unsigned long)participants.count);
        for (NSDictionary *p in participants) {
            NSString *pname = p[@"name"];
            BOOL resolved = ![pname isEqualToString:p[@"address"]];
            if (resolved)
                printf("    - %s <%s> (%s)\n",
                       [pname UTF8String],
                       [p[@"address"] UTF8String],
                       [p[@"service"] UTF8String]);
            else
                printf("    - %s (%s)\n",
                       [p[@"address"] UTF8String],
                       [p[@"service"] UTF8String]);
        }
    }
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// msg attachments — list attachments in a chat
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgAttachments(const char *chatRef, NSUInteger limit, BOOL jsonOutput) {
    if (!openMessagesDB()) return 1;

    NSString *chatGUID = resolveChatGUID(chatRef);
    if (!chatGUID) {
        fprintf(stderr, "Chat not found: %s\n", chatRef);
        return 1;
    }

    const char *sql =
        "SELECT a.ROWID, a.guid, a.filename, a.mime_type, a.total_bytes, "
        "a.transfer_name, a.created_date, a.is_outgoing, a.uti "
        "FROM attachment a "
        "JOIN message_attachment_join maj ON maj.attachment_id = a.ROWID "
        "JOIN message m ON m.ROWID = maj.message_id "
        "JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
        "JOIN chat c ON c.ROWID = cmj.chat_id "
        "WHERE c.guid = ? "
        "ORDER BY a.created_date DESC "
        "LIMIT ?";

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, sql, -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }
    sqlite3_bind_text(stmt, 1, [chatGUID UTF8String], -1, SQLITE_STATIC);
    sqlite3_bind_int(stmt, 2, limit > 0 ? (int)limit : 50);

    if (jsonOutput) {
        printf("[\n");
        int idx = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            if (idx > 0) printf(",\n");
            const char *aguid = (const char *)sqlite3_column_text(stmt, 1);
            const char *fname = (const char *)sqlite3_column_text(stmt, 2);
            const char *mime = (const char *)sqlite3_column_text(stmt, 3);
            int64_t bytes = sqlite3_column_int64(stmt, 4);
            const char *tname = (const char *)sqlite3_column_text(stmt, 5);
            int64_t created = sqlite3_column_int64(stmt, 6);
            int outgoing = sqlite3_column_int(stmt, 7);
            const char *uti = (const char *)sqlite3_column_text(stmt, 8);

            NSDate *d = dateFromChatDB(created);

            printf("  {\n");
            printf("    \"index\": %d,\n", idx + 1);
            printf("    \"guid\": \"%s\",\n", aguid ?: "");
            printf("    \"filename\": \"%s\",\n",
                   fname ? [jsonEscapeString([NSString stringWithUTF8String:fname]) UTF8String] : "");
            printf("    \"transfer_name\": \"%s\",\n", tname ?: "");
            printf("    \"mime_type\": \"%s\",\n", mime ?: "");
            printf("    \"uti\": \"%s\",\n", uti ?: "");
            printf("    \"size\": %lld,\n", bytes);
            printf("    \"is_outgoing\": %s,\n", outgoing ? "true" : "false");
            printf("    \"created\": \"%s\"\n",
                   d ? [isoDateString(d) UTF8String] : "");
            printf("  }");
            idx++;
        }
        printf("\n]\n");
    } else {
        printf("%-4s  %-30s  %-20s  %-10s  %s\n",
               "#", "Filename", "Type", "Size", "Date");
        printf("────  ──────────────────────────────  ────────────────────  ──────────  ────────────\n");

        int idx = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const char *fname = (const char *)sqlite3_column_text(stmt, 2);
            const char *mime = (const char *)sqlite3_column_text(stmt, 3);
            int64_t bytes = sqlite3_column_int64(stmt, 4);
            const char *tname = (const char *)sqlite3_column_text(stmt, 5);
            int64_t created = sqlite3_column_int64(stmt, 6);

            NSDate *d = dateFromChatDB(created);

            // Use transfer_name if filename is a full path
            NSString *displayName = nil;
            if (tname && strlen(tname) > 0) {
                displayName = [NSString stringWithUTF8String:tname];
            } else if (fname) {
                displayName = [[NSString stringWithUTF8String:fname] lastPathComponent];
            } else {
                displayName = @"(unknown)";
            }

            // Format size
            NSString *sizeStr;
            if (bytes < 1024) sizeStr = [NSString stringWithFormat:@"%lld B", bytes];
            else if (bytes < 1024*1024) sizeStr = [NSString stringWithFormat:@"%.1f KB", bytes/1024.0];
            else sizeStr = [NSString stringWithFormat:@"%.1f MB", bytes/(1024.0*1024.0)];

            printf("%-4d  %-30s  %-20s  %-10s  %s\n",
                   idx + 1,
                   [truncStr(displayName, 30) UTF8String],
                   mime ?: "?",
                   [sizeStr UTF8String],
                   [formatMsgDateShort(d) UTF8String]);
            idx++;
        }
        printf("\n%d attachments.\n", idx);
    }

    sqlite3_finalize(stmt);
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// AppleScript helper (group chats)
// ─────────────────────────────────────────────────────────────────────────────

// Escape a string for use inside an AppleScript double-quoted literal.
// Everything interpolated into a script goes through this: an unescaped quote
// would end the literal and the rest of the value would run as AppleScript.
static NSString *asEscape(NSString *s) {
    if (!s) return @"";
    NSString *e = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    return [e stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
}

// Sending, tapbacks, edit, unsend, typing, read/unread and delete are in msgapi.m.

// ─────────────────────────────────────────────────────────────────────────────
// msg group — group chat operations
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgGroupNew(int addrCount, char *addresses[], NSString *message,
                   NSString *service) {
    if (addrCount < 1) {
        fprintf(stderr, "At least one address is required.\n");
        return 1;
    }

    // Build AppleScript for group chat
    NSMutableString *script = [NSMutableString stringWithString:
        @"tell application \"Messages\"\n"];
    NSString *svc = service ?: @"iMessage";
    [script appendFormat:
        @"  set targetService to 1st account whose service type = %@\n",
        [svc isEqualToString:@"SMS"] ? @"SMS" : @"iMessage"];

    // Create the chat with participants
    [script appendString:@"  set theChat to make new text chat with properties {participants:{"];
    for (int i = 0; i < addrCount; i++) {
        if (i > 0) [script appendString:@", "];
        [script appendFormat:@"participant \"%@\" of targetService",
            asEscape([NSString stringWithUTF8String:addresses[i]])];
    }
    [script appendString:@"}}\n"];

    if (message && [message length] > 0) {
        NSString *escaped = asEscape(message);
        [script appendFormat:@"  send \"%@\" to theChat\n", escaped];
    }

    [script appendString:@"end tell"];

    NSString *errMsg = nil;
    runAppleScript(script, &errMsg);

    if (errMsg) {
        fprintf(stderr, "Failed to create group: %s\n", [errMsg UTF8String]);
        return 1;
    }

    printf("✓ Group chat created with %d participants.\n", addrCount);
    return 0;
}

int cmdMsgGroupRename(const char *chatRef, NSString *newName) {
    fprintf(stderr, "Renaming groups requires the Private API.\n");
    return 1;
}

int cmdMsgGroupAdd(const char *chatRef, const char *address) {
    fprintf(stderr, "Adding participants requires the Private API.\n");
    return 1;
}

int cmdMsgGroupRemove(const char *chatRef, const char *address) {
    fprintf(stderr, "Removing participants requires the Private API.\n");
    return 1;
}

int cmdMsgGroupLeave(const char *chatRef) {
    fprintf(stderr, "Leaving groups requires the Private API.\n");
    return 1;
}

// ─────────────────────────────────────────────────────────────────────────────
// msg schedule — scheduled messages
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgScheduleList(BOOL jsonOutput) {
    if (!openMessagesDB()) return 1;

    const char *sql =
        "SELECT m.ROWID, m.guid, msgtext(m.text, m.attributedBody) AS text, m.date, m.handle_id, "
        "h.id as handle_address, m.service "
        "FROM message m "
        "LEFT JOIN handle h ON h.ROWID = m.handle_id "
        "WHERE m.schedule_type = 2 AND m.schedule_state = 0 "
        "ORDER BY m.date ASC";

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, sql, -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }

    if (jsonOutput) {
        printf("[\n");
        int idx = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            if (idx > 0) printf(",\n");
            const char *guid = (const char *)sqlite3_column_text(stmt, 1);
            const char *text = (const char *)sqlite3_column_text(stmt, 2);
            int64_t date = sqlite3_column_int64(stmt, 3);
            const char *handle = (const char *)sqlite3_column_text(stmt, 5);
            const char *svc = (const char *)sqlite3_column_text(stmt, 6);

            NSDate *d = dateFromChatDB(date);

            printf("  {\n");
            printf("    \"guid\": \"%s\",\n", guid ?: "");
            printf("    \"text\": \"%s\",\n",
                   text ? [jsonEscapeString([NSString stringWithUTF8String:text]) UTF8String] : "");
            printf("    \"scheduled_for\": \"%s\",\n",
                   d ? [isoDateString(d) UTF8String] : "");
            printf("    \"recipient\": \"%s\",\n", handle ?: "");
            printf("    \"service\": \"%s\"\n", svc ?: "");
            printf("  }");
            idx++;
        }
        printf("\n]\n");
    } else {
        int idx = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const char *text = (const char *)sqlite3_column_text(stmt, 2);
            int64_t date = sqlite3_column_int64(stmt, 3);
            const char *handle = (const char *)sqlite3_column_text(stmt, 5);

            NSDate *d = dateFromChatDB(date);

            printf("%d. [%s] → %s: %s\n",
                   idx + 1,
                   d ? [formatMsgDate(d) UTF8String] : "?",
                   handle ?: "?",
                   text ?: "(no text)");
            idx++;
        }
        if (idx == 0) {
            printf("No scheduled messages.\n");
        }
    }

    sqlite3_finalize(stmt);
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// msg check — check iMessage availability for an address
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgCheck(const char *address) {
    if (!openMessagesDB()) return 1;

    // Check if address exists in handles
    // The history stores numbers as +13175550100; accept any common spelling.
    NSString *asTyped = [NSString stringWithUTF8String:address];
    NSString *normalized = ciderNormalizeHandle(asTyped) ?: asTyped;
    const char *sql =
        "SELECT id, service FROM handle WHERE id = ? OR id = ? ORDER BY ROWID DESC";

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, sql, -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }
    sqlite3_bind_text(stmt, 1, [asTyped UTF8String], -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(stmt, 2, [normalized UTF8String], -1, SQLITE_TRANSIENT);

    BOOL found = NO;
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        const char *svc = (const char *)sqlite3_column_text(stmt, 1);
        printf("  %s: %s ✓\n", [normalized UTF8String], svc ?: "?");
        found = YES;
    }
    sqlite3_finalize(stmt);

    if (!found) {
        printf("  %s: not found in message history\n", address);
        printf("  (Note: this only checks local history, not Apple's servers)\n");
        return 1;
    }
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// msg export — export a conversation
// ─────────────────────────────────────────────────────────────────────────────

int cmdMsgExport(const char *chatRef, NSString *outputPath, NSString *format) {
    if (!openMessagesDB()) return 1;

    NSString *chatGUID = resolveChatGUID(chatRef);
    if (!chatGUID) {
        fprintf(stderr, "Chat not found: %s\n", chatRef);
        return 1;
    }

    // Get all messages
    const char *sql =
        "SELECT m.ROWID, msgtext(m.text, m.attributedBody) AS text, m.date, m.is_from_me, h.id as handle_address, "
        "m.cache_has_attachments "
        "FROM message m "
        "JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
        "JOIN chat c ON c.ROWID = cmj.chat_id "
        "LEFT JOIN handle h ON h.ROWID = m.handle_id "
        "WHERE c.guid = ? AND msgtext(m.text, m.attributedBody) IS NOT NULL "
        "ORDER BY m.date ASC";

    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(g_msgDB, sql, -1, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "Query failed: %s\n", sqlite3_errmsg(g_msgDB));
        return 1;
    }
    sqlite3_bind_text(stmt, 1, [chatGUID UTF8String], -1, SQLITE_STATIC);

    NSString *path = outputPath ?: [NSString stringWithFormat:@"chat-export.txt"];

    FILE *fp = fopen([path UTF8String], "w");
    if (!fp) {
        fprintf(stderr, "Cannot write to: %s\n", [path UTF8String]);
        sqlite3_finalize(stmt);
        return 1;
    }

    fprintf(fp, "Chat export: %s\n", [chatGUID UTF8String]);
    fprintf(fp, "Exported: %s\n\n",
            [formatMsgDate([NSDate date]) UTF8String]);

    int count = 0;
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        int64_t rowid = sqlite3_column_int64(stmt, 0);
        const char *text = (const char *)sqlite3_column_text(stmt, 1);
        int64_t date = sqlite3_column_int64(stmt, 2);
        int isFromMe = sqlite3_column_int(stmt, 3);
        const char *handle = (const char *)sqlite3_column_text(stmt, 4);
        int hasAttach = sqlite3_column_int(stmt, 5);

        NSDate *d = dateFromChatDB(date);

        NSString *body = displayMsgText(text ? [NSString stringWithUTF8String:text] : nil,
                                        hasAttach, rowid);
        fprintf(fp, "[%s] %s: %s%s\n",
                d ? [formatMsgDate(d) UTF8String] : "",
                isFromMe ? "Me" : (handle ?: "?"),
                [body UTF8String],
                hasAttach ? " 📎" : "");
        count++;
    }

    fclose(fp);
    sqlite3_finalize(stmt);

    printf("✓ Exported %d messages to %s\n", count, [path UTF8String]);
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// Help text
// ─────────────────────────────────────────────────────────────────────────────

void printMsgHelp(void) {
    printf(
"cider msg v" VERSION " — iMessage CLI\n"
"\n"
"READ:\n"
"  list                 List conversations\n"
"  show <chat>          View messages in a conversation\n"
"  search <text>        Search all messages\n"
"  context <msg-id>     Show messages around one message\n"
"  info <chat>          Chat details & participants\n"
"  count [chat]         Message statistics\n"
"  contacts             Numbers and emails in your message history\n"
"  attachments <chat>   List attachments in a chat\n"
"  export <chat>        Export a conversation to a file\n"
"  schedule             List scheduled messages\n"
"  check <address>      Check if an address is in your history\n"
"  lookup <name>        Show the numbers a contact name could mean\n"
"\n"
"SEND:\n"
"  send <who> <text>    Send a message\n"
"  attach <who> <file>  Send a file\n"
"  group new <who> ...  Start a group chat\n"
"\n"
"CHANGE:\n"
"  react <chat> <msg> <reaction>   Add a tapback (--remove takes it back)\n"
"  edit <msg-id> <text>            Edit a message you sent\n"
"  unsend <msg-id>                 Unsend a message you sent\n"
"  read <chat>, unread <chat>      Mark a conversation read or unread\n"
"  typing <chat>                   Show the typing indicator\n"
"  delete --message <msg-id>       Delete one message\n"
"  delete <chat>                   Delete a whole conversation (asks first)\n"
"  helper [status|start|stop]      cider's helper inside Messages\n"
"\n"
"NOT BUILT YET:\n"
"  group rename, group add, group remove, group leave\n"
"\n"
"WHO / CHAT:\n"
"  317-555-0100         Phone number, in any common spelling\n"
"  user@example.com     Email address\n"
"  \"Ann Lee\"            Contact name (cider never guesses between people)\n"
"  <N>                  Chat number from 'cider msg list'\n"
"  iMessage;-;+1...     Full chat id\n"
"  iMessage;+;chat1...  A group's chat id (shown as guid by 'list --json')\n"
"  \"The Team\"           A group's name, when exactly one group has it\n"
"\n"
"Sending and everything under CHANGE go through a small helper that cider\n"
"loads into Messages. It loads itself the first time it is needed (Messages\n"
"restarts once) and needs System Integrity Protection to be off.\n"
"\n"
"Run 'cider msg <subcommand> --help' for details.\n"
    );
}

void printMsgSubcommandHelp(const char *sub) {
    if (strcmp(sub, "list") == 0) {
        printf(
"cider msg list [options]\n"
"\n"
"  List conversations, most recent first.\n"
"\n"
"  --limit N      Number of conversations (default 50)\n"
"  --service S    Filter by service (iMessage, SMS)\n"
"  --json         JSON output\n"
"\n"
"  Examples:\n"
"    cider msg list\n"
"    cider msg list --limit 10\n"
"    cider msg list --service iMessage --json\n"
        );
    } else if (strcmp(sub, "show") == 0) {
        printf(
"cider msg show <chat> [options]\n"
"\n"
"  View messages in a conversation.\n"
"\n"
"  <chat>         Chat index, phone number, email, or GUID\n"
"  --limit N      Number of messages (default 50)\n"
"  --after DATE   Show messages after date\n"
"  --before DATE  Show messages before date\n"
"  --json         JSON output\n"
"\n"
"  Examples:\n"
"    cider msg show 1\n"
"    cider msg show +1234567890 --limit 100\n"
"    cider msg show 1 --after 2024-01-01 --json\n"
        );
    } else if (strcmp(sub, "context") == 0) {
        printf(
"cider msg context <message-guid> [options]\n"
"\n"
"  Show messages around a specific message in its conversation.\n"
"  Use message GUIDs from 'cider msg search --json' or 'cider msg show --json'.\n"
"\n"
"  --context N    Messages before/after (default 10)\n"
"  --before       Only show older messages (scroll up)\n"
"  --after        Only show newer messages (scroll down)\n"
"  --json         JSON output\n"
"\n"
"  Examples:\n"
"    cider msg search \"dinner\" --json       # find the GUID\n"
"    cider msg context <guid>               # 10 before + 10 after\n"
"    cider msg context <guid> --context 20  # wider window\n"
"    cider msg context <guid> --before      # scroll up\n"
"    cider msg context <guid> --after       # scroll down\n"
        );
    } else if (strcmp(sub, "search") == 0) {
        printf(
"cider msg search <query> [options]\n"
"\n"
"  Search all messages for text.\n"
"\n"
"  --limit N      Max results (default 50)\n"
"  --json         JSON output\n"
"\n"
"  Examples:\n"
"    cider msg search \"dinner tonight\"\n"
"    cider msg search \"flight\" --limit 20 --json\n"
        );
    } else if (strcmp(sub, "info") == 0) {
        printf(
"cider msg info <chat>\n"
"\n"
"  Show detailed information about a chat.\n"
"\n"
"  --json         JSON output\n"
"\n"
"  Examples:\n"
"    cider msg info 1\n"
"    cider msg info +1234567890 --json\n"
        );
    } else if (strcmp(sub, "count") == 0) {
        printf(
"cider msg count [chat]\n"
"\n"
"  Show message statistics. Without a chat argument,\n"
"  shows global database statistics.\n"
"\n"
"  --json         JSON output\n"
"\n"
"  Examples:\n"
"    cider msg count\n"
"    cider msg count 1 --json\n"
        );
    } else if (strcmp(sub, "contacts") == 0) {
        printf(
"cider msg contacts [options]\n"
"\n"
"  List known contacts/handles from message history.\n"
"\n"
"  --limit N      Max results (default 100)\n"
"  --service S    Filter by service\n"
"  --json         JSON output\n"
        );
    } else if (strcmp(sub, "export") == 0) {
        printf(
"cider msg export <chat> [options]\n"
"\n"
"  Export a conversation to a text file.\n"
"\n"
"  -o PATH        Output file path (default: chat-export.txt)\n"
"\n"
"  Examples:\n"
"    cider msg export 1\n"
"    cider msg export +1234567890 -o convo.txt\n"
        );
    } else if (strcmp(sub, "group") == 0) {
        printf(
"cider msg group <action> [options]\n"
"\n"
"  Group chat operations.\n"
"\n"
"  new <addr1> [addr2] ...   Create a group chat\n"
"    --message TEXT           Send initial message\n"
"    --service S              Service (default iMessage)\n"
"\n"
"  rename <chat> <name>      Rename group (Private API)\n"
"  add <chat> <address>      Add participant (Private API)\n"
"  remove <chat> <address>   Remove participant (Private API)\n"
"  leave <chat>              Leave group (Private API)\n"
"\n"
"  Examples:\n"
"    cider msg group new +1234567890 +0987654321 --message \"Hey all!\"\n"
        );
    } else if (strcmp(sub, "send") == 0) {
        printf(
"cider msg send <who> <message> [options]\n"
"  Send a text message.\n"
"  <who>          Phone number, email, or contact name (quote names with spaces),\n"
"                 or an existing group: its chat id or its name\n"
"  <message>      Text to send (or pipe it on stdin)\n"
"  --service S    iMessage (default) or SMS. A group's chat id already says which.\n"
"  --pick N       When a name matches several numbers, use number N from the list\n"
"  --dry-run      Show who it would go to, send nothing\n"
"  --json         JSON output (includes the new message's id)\n"
"\n"
"  If a name matches more than one person, nothing is sent: cider lists the\n"
"  matches and you choose with --pick or by using the number.\n"
"  Examples:\n"
"    cider msg send 317-555-0100 \"Hey, what's up?\"\n"
"    cider msg send \"Ann Lee\" \"Running late\"\n"
"    cider msg send \"Ann Lee\" \"Running late\" --pick 2\n"
"    cider msg send \"iMessage;+;chat123456789\" \"See you all at 7\"\n"
"    cider msg send \"The Team\" \"See you all at 7\" --dry-run\n"
"    echo \"Hello\" | cider msg send +13175550100\n"
        );
    } else if (strcmp(sub, "attach") == 0) {
        printf(
"cider msg attach <who> <file> [options]\n"
"  Send a file. <who> and the options are the same as for 'send'.\n"
"  Examples:\n"
"    cider msg attach 317-555-0100 ~/photo.jpg\n"
"    cider msg attach \"Ann Lee\" report.pdf --dry-run\n"
        );
    } else if (strcmp(sub, "lookup") == 0) {
        printf(
"cider msg lookup <name or number> [--json]\n"
"  Show every phone number and email a contact name could mean, numbered\n"
"  the way --pick counts them, with when you last messaged each.\n"
"  Given a number or email instead, shows whose it is.\n"
        );
    } else if (strcmp(sub, "react") == 0) {
        printf(
"cider msg react <chat> <message> <reaction> [--remove]\n"
"  Add a tapback to a message, or take it back with --remove.\n"
"  <message>      A message id, or N for the Nth most recent message (1 = newest)\n"
"  <reaction>     love, like, dislike, laugh, emphasize, question\n"
"  Examples:\n"
"    cider msg react 317-555-0100 1 love\n"
"    cider msg react 317-555-0100 1 love --remove\n"
        );
    } else if (strcmp(sub, "edit") == 0) {
        printf(
"cider msg edit <message-id> <new text>\n"
"  Edit a message you sent. Messages allows this for 15 minutes after\n"
"  sending, up to five times. Get ids from 'cider msg show <chat> --json'.\n"
        );
    } else if (strcmp(sub, "unsend") == 0) {
        printf(
"cider msg unsend <message-id>\n"
"  Unsend a message you sent. Messages allows this for 2 minutes after sending.\n"
        );
    } else if (strcmp(sub, "read") == 0 || strcmp(sub, "unread") == 0) {
        printf(
"cider msg read <chat>\n"
"cider msg unread <chat>\n"
"  Mark a conversation read or unread. Unread only works when the last\n"
"  message in the conversation came from the other person.\n"
        );
    } else if (strcmp(sub, "typing") == 0) {
        printf(
"cider msg typing <chat> [--seconds N] [--stop]\n"
"  Show the typing indicator to the other person for N seconds (default 5,\n"
"  at most 60), then stop. --stop only turns it off.\n"
        );
    } else if (strcmp(sub, "delete") == 0) {
        printf(
"cider msg delete --message <message-id>\n"
"cider msg delete <chat> [--yes]\n"
"  Delete one message, or a whole conversation. Deleting a conversation asks\n"
"  for confirmation unless --yes is given. Deleted items stay in Messages'\n"
"  Recently Deleted for 30 days.\n"
        );
    } else if (strcmp(sub, "helper") == 0) {
        printf(
"cider msg helper [status|start|stop|path]\n"
"  cider's helper is a small library loaded into Messages.app so that send,\n"
"  react, edit, unsend, typing, read/unread and delete can use the same\n"
"  internal calls the app itself uses. It never touches the screen.\n"
"    status   Is it loaded?\n"
"    start    Restart Messages with the helper loaded\n"
"    stop     Restart Messages without it\n"
"    path     Where the helper library is\n"
"  Needs System Integrity Protection off. Set CIDER_MSG_NO_RESTART=1 to stop\n"
"  cider from restarting Messages by itself.\n"
        );
    } else if (strcmp(sub, "attachments") == 0) {
        printf(
"cider msg attachments <chat> [--limit N] [--json]\n"
"  List the files sent and received in a conversation, newest first:\n"
"  name, type, size, date and where the file is on disk.\n"
"    cider msg attachments \"Ann Lee\" --limit 10\n"
        );
    } else if (strcmp(sub, "schedule") == 0) {
        printf(
"cider msg schedule [--json]\n"
"  List messages that are scheduled to send later (Send Later in Messages).\n"
"  Read only: cider does not create or cancel scheduled messages.\n"
        );
    } else if (strcmp(sub, "check") == 0) {
        printf(
"cider msg check <number or email>\n"
"  Says whether you have message history with an address, and over which\n"
"  service (iMessage, SMS). Exits 1 when there is none. It reads your own\n"
"  history only; it does not ask Apple whether the address has iMessage.\n"
"    cider msg check 555-010-0100\n"
        );
    } else {
        printf("No detailed help for '%s'. Run 'cider msg --help'.\n", sub);
    }
}
