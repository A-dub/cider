/**
 * msghelper.m — cider's helper inside Messages.app
 *
 * Tapbacks, edit, unsend, typing, read/unread and delete have no public API:
 * only Messages.app itself is allowed to ask the message daemon for them.
 * So this small library is loaded into Messages (DYLD_INSERT_LIBRARIES; needs
 * System Integrity Protection off) and calls the same internal IMCore methods
 * the app's own buttons call. It never touches the user interface.
 *
 * cider talks to it through a mailbox folder inside Messages' sandbox:
 *     ~/Library/Containers/com.apple.MobileSMS/Data/tmp/cider-msg/
 *   cider writes   req-<id>.json   {"action": "...", ...}
 *   helper writes  res-<id>.json   {"ok": true|false, ...}
 *   helper.json    {"pid": ..., "version": ...}   written once at load
 *
 * The same approach as BlueBubbles' Private API helper; the code is cider's own.
 */

#import <Foundation/Foundation.h>
#import <Contacts/Contacts.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <pwd.h>

#define CIDER_HELPER_VERSION 8

static NSString *gDir = nil;
static dispatch_source_t gDirSource = nil;
static dispatch_source_t gTimer = nil;

// ─────────────────────────────────────────────────────────────────────────────
// Small helpers
// ─────────────────────────────────────────────────────────────────────────────

static SEL S(NSString *name) { return NSSelectorFromString(name); }

static NSDictionary *failure(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static NSDictionary *failure(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    return @{@"ok": @NO, @"error": msg};
}

static void respond(NSString *reqId, NSDictionary *res) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:res options:0 error:nil];
    if (!data) data = [@"{\"ok\":false,\"error\":\"could not encode the reply\"}" dataUsingEncoding:NSUTF8StringEncoding];
    NSString *path = [gDir stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"res-%@.json", reqId]];
    [data writeToFile:path atomically:YES];
}

// ─────────────────────────────────────────────────────────────────────────────
// IMCore lookups
// ─────────────────────────────────────────────────────────────────────────────

static id chatRegistry(void) {
    Class cls = NSClassFromString(@"IMChatRegistry");
    if (!cls) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(cls, S(@"sharedInstance"));
}

// chat.db stores "iMessage;-;+15551234567"; newer systems may register the same
// chat in memory as "any;-;+15551234567", so try the variants.
static id chatForGUID(NSString *guid) {
    id reg = chatRegistry();
    if (!reg || guid.length == 0) return nil;
    NSMutableArray *tries = [NSMutableArray arrayWithObject:guid];
    NSArray *parts = [guid componentsSeparatedByString:@";"];
    if (parts.count == 3) {
        for (NSString *svc in @[@"any", @"iMessage", @"SMS"]) {
            NSString *g = [NSString stringWithFormat:@"%@;%@;%@", svc, parts[1], parts[2]];
            if (![tries containsObject:g]) [tries addObject:g];
        }
    }
    if ([reg respondsToSelector:S(@"existingChatWithGUID:")]) {
        for (NSString *g in tries) {
            id chat = ((id (*)(id, SEL, id))objc_msgSend)(reg, S(@"existingChatWithGUID:"), g);
            if (chat) return chat;
        }
    }
    if (parts.count == 3 && [reg respondsToSelector:S(@"existingChatWithChatIdentifier:")]) {
        id chat = ((id (*)(id, SEL, id))objc_msgSend)(reg, S(@"existingChatWithChatIdentifier:"), parts[2]);
        if (chat) return chat;
    }
    return nil;
}

// Load one message by GUID (asynchronous in IMCore) and hand it to `done` on the
// main queue. `done` gets nil if it is not found or does not arrive in time.
static void loadMessage(NSString *guid, void (^done)(id message)) {
    Class cls = NSClassFromString(@"IMChatHistoryController");
    id controller = cls ? ((id (*)(id, SEL))objc_msgSend)(cls, S(@"sharedInstance")) : nil;
    if (!controller || ![controller respondsToSelector:S(@"loadMessageWithGUID:completionBlock:")]) {
        done(nil);
        return;
    }
    __block BOOL finished = NO;
    void (^completion)(id) = ^(id message) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finished) return;
            finished = YES;
            done(message);
        });
    };
    ((void (*)(id, SEL, id, id))objc_msgSend)(
        controller, S(@"loadMessageWithGUID:completionBlock:"), guid, completion);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (finished) return;
        finished = YES;
        done(nil);
    });
}

static id messageItemOf(id message) {
    if (!message || ![message respondsToSelector:S(@"_imMessageItem")]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(message, S(@"_imMessageItem"));
}

// The "part" of a message that a tapback, edit or unsend applies to.
static id messagePart(id message, NSInteger partIndex) {
    id item = messageItemOf(message);
    if (!item || ![item respondsToSelector:S(@"_newChatItems")]) return nil;
    id produced = ((id (*)(id, SEL))objc_msgSend)(item, S(@"_newChatItems"));
    NSArray *items = [produced isKindOfClass:[NSArray class]] ? produced : (produced ? @[produced] : @[]);
    Class partClass = NSClassFromString(@"IMMessagePartChatItem");
    id first = nil;
    for (id ci in items) {
        if (partClass && ![ci isKindOfClass:partClass]) continue;
        if (!first) first = ci;
        if ([ci respondsToSelector:S(@"index")] &&
            ((NSInteger (*)(id, SEL))objc_msgSend)(ci, S(@"index")) == partIndex) return ci;
    }
    return partIndex == 0 ? first : nil;
}

// Everything a message shows in the conversation (all parts, or the note
// left behind by an unsent message).
static NSArray *messageChatItems(id message) {
    id item = messageItemOf(message);
    if (!item || ![item respondsToSelector:S(@"_newChatItems")]) return @[];
    id produced = ((id (*)(id, SEL))objc_msgSend)(item, S(@"_newChatItems"));
    return [produced isKindOfClass:[NSArray class]] ? produced : (produced ? @[produced] : @[]);
}

static id serviceNamed(NSString *name) {
    Class cls = NSClassFromString(@"IMService") ?: NSClassFromString(@"IMServiceImpl");
    SEL sel = [name isEqualToString:@"SMS"] ? S(@"smsService") : S(@"iMessageService");
    if (!cls || ![cls respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(cls, sel);
}

// The conversation with one address on one service; started if there is none yet.
static id chatForAddress(NSString *address, NSString *service, NSString **why) {
    id reg = chatRegistry();
    if (!reg) { if (why) *why = @"Messages' chat registry is not available"; return nil; }
    if ([reg respondsToSelector:S(@"existingChatWithGUID:")]) {
        for (NSString *prefix in @[service, @"any"]) {
            NSString *g = [NSString stringWithFormat:@"%@;-;%@", prefix, address];
            id chat = ((id (*)(id, SEL, id))objc_msgSend)(reg, S(@"existingChatWithGUID:"), g);
            if (chat) return chat;
        }
    }
    Class acClass = NSClassFromString(@"IMAccountController");
    id controller = acClass ? ((id (*)(id, SEL))objc_msgSend)(acClass, S(@"sharedInstance")) : nil;
    id svc = serviceNamed(service);
    id account = (controller && svc) ? ((id (*)(id, SEL, id))objc_msgSend)(controller, S(@"bestAccountForService:"), svc) : nil;
    if (!account) { if (why) *why = [NSString stringWithFormat:@"no signed-in %@ account", service]; return nil; }
    id handle = ((id (*)(id, SEL, id))objc_msgSend)(account, S(@"imHandleWithID:"), address);
    if (!handle) { if (why) *why = [NSString stringWithFormat:@"%@ is not an address %@ can reach", address, service]; return nil; }
    id chat = ((id (*)(id, SEL, id))objc_msgSend)(reg, S(@"chatWithHandle:"), handle);
    if (!chat && why) *why = @"Messages could not start the conversation";
    return chat;
}

// 0x100005 = finished + from me + the bit Messages sets on messages it composes
static const unsigned long long kOutgoingFlags = 0x100005ULL;

static NSDictionary *sendText(id chat, NSString *text) {
    Class msgClass = NSClassFromString(@"IMMessage");
    NSAttributedString *body = [[NSAttributedString alloc]
        initWithString:text attributes:@{@"__kIMMessagePartAttributeName": @0}];
    id message = ((id (*)(id, SEL, id, unsigned long long, id))objc_msgSend)(
        msgClass, S(@"instantMessageWithText:flags:threadIdentifier:"), body, kOutgoingFlags, nil);
    if (!message) return failure(@"Messages could not build the message");
    ((void (*)(id, SEL, id))objc_msgSend)(chat, S(@"sendMessage:"), message);
    id guid = ((id (*)(id, SEL))objc_msgSend)(message, S(@"guid"));
    return @{@"ok": @YES, @"guid": guid ?: @""};
}

// `path` must be somewhere Messages can read (cider copies the file into the mailbox).
static NSDictionary *sendFile(id chat, NSString *path, NSString *filename) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm isReadableFileAtPath:path]) return failure(@"Messages cannot read %@", path);
    Class centerClass = NSClassFromString(@"IMFileTransferCenter");
    id center = centerClass ? ((id (*)(id, SEL))objc_msgSend)(centerClass, S(@"sharedInstance")) : nil;
    NSString *(*persistentPath)(NSString *, NSString *, NSString *, NSString *) =
        (NSString *(*)(NSString *, NSString *, NSString *, NSString *))dlsym(RTLD_DEFAULT, "IMAttachmentPersistentPath");
    if (!center || !persistentPath) return failure(@"this macOS has no file-transfer interface");

    NSURL *src = [NSURL fileURLWithPath:path];
    NSString *tguid = ((id (*)(id, SEL, id))objc_msgSend)(center, S(@"guidForNewOutgoingTransferWithLocalURL:"), src);
    id transfer = tguid ? ((id (*)(id, SEL, id))objc_msgSend)(center, S(@"transferForGUID:"), tguid) : nil;
    if (!transfer) return failure(@"Messages could not start a file transfer");
    NSString *mime = ((id (*)(id, SEL))objc_msgSend)(transfer, S(@"mimeType"));
    NSString *uti = ((id (*)(id, SEL))objc_msgSend)(transfer, S(@"type"));
    NSString *dest = persistentPath(tguid, filename, mime, uti);
    if (dest.length == 0) return failure(@"Messages gave no place to store the attachment");
    // Messages is sandboxed, so "home" here is its container, which the
    // sending service is not allowed to read. Attachments really live under
    // the person's own ~/Library/Messages, which Messages may write to.
    NSString *boxHome = NSHomeDirectory();
    struct passwd *pw = getpwuid(getuid());
    NSString *realHome = (pw && pw->pw_dir) ? @(pw->pw_dir) : nil;
    if (realHome.length && ![realHome isEqualToString:boxHome] && [dest hasPrefix:boxHome])
        dest = [realHome stringByAppendingString:[dest substringFromIndex:boxHome.length]];
    NSError *err = nil;
    [fm createDirectoryAtPath:[dest stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:dest error:nil];
    if (![fm copyItemAtPath:path toPath:dest error:&err]) return failure(@"could not store the attachment: %@", err.localizedDescription);
    ((void (*)(id, SEL, id, id))objc_msgSend)(center, S(@"retargetTransfer:toPath:"), tguid, dest);
    @try { [transfer setValue:[NSURL fileURLWithPath:dest] forKey:@"localURL"]; } @catch (NSException *e) {}
    // Registering tells the sending service about the file; accepting is what
    // lets it start. Without the second call the message is stored but never sent.
    ((void (*)(id, SEL, id))objc_msgSend)(center, S(@"registerTransferWithDaemon:"), tguid);
    if ([center respondsToSelector:S(@"acceptTransfer:")])
        ((void (*)(id, SEL, id))objc_msgSend)(center, S(@"acceptTransfer:"), tguid);

    unichar marker = 0xFFFC;
    NSAttributedString *body = [[NSAttributedString alloc]
        initWithString:[NSString stringWithCharacters:&marker length:1]
            attributes:@{@"__kIMFileTransferGUIDAttributeName": tguid,
                         @"__kIMFilenameAttributeName": filename,
                         @"__kIMMessagePartAttributeName": @0,
                         @"__kIMBaseWritingDirectionAttributeName": @"-1"}];
    Class msgClass = NSClassFromString(@"IMMessage");
    id message = ((id (*)(id, SEL, id, id, id, unsigned long long, id))objc_msgSend)(
        msgClass, S(@"instantMessageWithText:messageSubject:fileTransferGUIDs:flags:threadIdentifier:"),
        body, nil, @[tguid], kOutgoingFlags, nil);
    if (!message) return failure(@"Messages could not build the message");
    ((void (*)(id, SEL, id))objc_msgSend)(chat, S(@"sendMessage:"), message);
    id guid = ((id (*)(id, SEL))objc_msgSend)(message, S(@"guid"));
    return @{@"ok": @YES, @"guid": guid ?: @"", @"transfer": tguid};
}

// The address book as Messages sees it. cider asks for this when it is run
// from somewhere macOS will not let it read Contacts itself (for example a
// background service, where no permission prompt can appear).
static NSDictionary *allContacts(void) {
    CNAuthorizationStatus status = [CNContactStore authorizationStatusForEntityType:CNEntityTypeContacts];
    if (status != CNAuthorizationStatusAuthorized)
        return failure(@"Messages itself is not allowed to read Contacts (status %ld)", (long)status);
    CNContactStore *store = [[CNContactStore alloc] init];
    NSArray *keys = @[CNContactIdentifierKey, CNContactGivenNameKey, CNContactFamilyNameKey,
                      CNContactNicknameKey, CNContactOrganizationNameKey,
                      CNContactPhoneNumbersKey, CNContactEmailAddressesKey];
    CNContactFetchRequest *req = [[CNContactFetchRequest alloc] initWithKeysToFetch:keys];
    req.unifyResults = YES;
    NSMutableArray *out = [NSMutableArray array];
    NSError *err = nil;
    [store enumerateContactsWithFetchRequest:req error:&err usingBlock:^(CNContact *c, BOOL *stop) {
        NSMutableArray *phones = [NSMutableArray array], *emails = [NSMutableArray array];
        for (CNLabeledValue<CNPhoneNumber *> *p in c.phoneNumbers)
            [phones addObject:@{@"label": p.label ? [CNLabeledValue localizedStringForLabel:p.label] : @"",
                                @"value": p.value.stringValue ?: @""}];
        for (CNLabeledValue<NSString *> *e in c.emailAddresses)
            [emails addObject:@{@"label": e.label ? [CNLabeledValue localizedStringForLabel:e.label] : @"",
                                @"value": e.value ?: @""}];
        NSString *name = [[NSString stringWithFormat:@"%@ %@", c.givenName ?: @"", c.familyName ?: @""]
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        [out addObject:@{@"id": c.identifier ?: @"", @"name": name, @"nickname": c.nickname ?: @"",
                         @"org": c.organizationName ?: @"", @"phones": phones, @"emails": emails}];
    }];
    if (err && out.count == 0) return failure(@"could not read Contacts: %@", err.localizedDescription);
    return @{@"ok": @YES, @"contacts": out};
}

static NSDictionary *chatSummary(id chat) {
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithObject:@YES forKey:@"ok"];
    @try {
        id guid = ((id (*)(id, SEL))objc_msgSend)(chat, S(@"guid"));
        if (guid) d[@"guid"] = guid;
        if ([chat respondsToSelector:S(@"unreadMessageCount")])
            d[@"unread"] = @(((NSUInteger (*)(id, SEL))objc_msgSend)(chat, S(@"unreadMessageCount")));
        if ([chat respondsToSelector:S(@"localUserIsTyping")])
            d[@"typing"] = @((BOOL)((BOOL (*)(id, SEL))objc_msgSend)(chat, S(@"localUserIsTyping")));
    } @catch (NSException *e) {}
    return d;
}

// ─────────────────────────────────────────────────────────────────────────────
// Actions
// ─────────────────────────────────────────────────────────────────────────────

static void handleRequest(NSString *reqId, NSDictionary *req) {
    NSString *action = req[@"action"];
    if (![action isKindOfClass:[NSString class]]) { respond(reqId, failure(@"no action given")); return; }

    if ([action isEqualToString:@"ping"]) {
        respond(reqId, @{@"ok": @YES, @"version": @(CIDER_HELPER_VERSION), @"pid": @(getpid()),
                         @"imcore": @(chatRegistry() != nil),
                         @"os": [[NSProcessInfo processInfo] operatingSystemVersionString]});
        return;
    }

    if ([action isEqualToString:@"contacts"]) {
        @try { respond(reqId, allContacts()); }
        @catch (NSException *e) { respond(reqId, failure(@"Messages raised %@: %@", e.name, e.reason)); }
        return;
    }

    if ([action isEqualToString:@"send"] || [action isEqualToString:@"send_file"]) {
        // To an existing conversation by its id ("chat": how a group is addressed),
        // or to one address ("address"), whose conversation is started if need be.
        NSString *address = req[@"address"], *toChat = req[@"chat"], *service = req[@"service"] ?: @"iMessage";
        BOOL byChat = [toChat isKindOfClass:[NSString class]] && toChat.length > 0;
        if (!byChat && (![address isKindOfClass:[NSString class]] || address.length == 0)) { respond(reqId, failure(@"no address given")); return; }
        @try {
            NSString *why = nil;
            id target = byChat ? chatForGUID(toChat) : chatForAddress(address, service, &why);
            if (!target && byChat) { respond(reqId, failure(@"Messages has no conversation %@", toChat)); return; }
            if (!target) { respond(reqId, failure(@"%@", why ?: @"no conversation")); return; }
            if ([action isEqualToString:@"send"]) {
                NSString *text = req[@"text"];
                if (![text isKindOfClass:[NSString class]] || text.length == 0) { respond(reqId, failure(@"no text given")); return; }
                respond(reqId, sendText(target, text));
            } else {
                NSString *path = req[@"path"], *filename = req[@"filename"];
                if (![path isKindOfClass:[NSString class]] || ![filename isKindOfClass:[NSString class]]) { respond(reqId, failure(@"no file given")); return; }
                respond(reqId, sendFile(target, path, filename));
            }
        } @catch (NSException *e) {
            respond(reqId, failure(@"Messages raised %@: %@", e.name, e.reason));
        }
        return;
    }

    NSString *chatGuid = req[@"chat"];
    id chat = [chatGuid isKindOfClass:[NSString class]] ? chatForGUID(chatGuid) : nil;
    if (!chat) { respond(reqId, failure(@"Messages has no conversation %@", chatGuid ?: @"(none)")); return; }

    @try {
        if ([action isEqualToString:@"chat_info"]) {
            respond(reqId, chatSummary(chat));
        } else if ([action isEqualToString:@"typing"]) {
            BOOL on = [req[@"on"] boolValue];
            ((void (*)(id, SEL, BOOL))objc_msgSend)(chat, S(@"setLocalUserIsTyping:"), on);
            respond(reqId, chatSummary(chat));
        } else if ([action isEqualToString:@"read"]) {
            ((void (*)(id, SEL))objc_msgSend)(chat, S(@"markAllMessagesAsRead"));
            respond(reqId, chatSummary(chat));
        } else if ([action isEqualToString:@"unread"]) {
            if (![chat respondsToSelector:S(@"markLastMessageAsUnread")]) {
                respond(reqId, failure(@"this macOS cannot mark a conversation unread"));
            } else {
                ((void (*)(id, SEL))objc_msgSend)(chat, S(@"markLastMessageAsUnread"));
                respond(reqId, chatSummary(chat));
            }
        } else if ([action isEqualToString:@"delete_chat"]) {
            if ([chat respondsToSelector:S(@"remove")]) {
                ((void (*)(id, SEL))objc_msgSend)(chat, S(@"remove"));
                respond(reqId, @{@"ok": @YES});
            } else {
                respond(reqId, failure(@"this macOS has no way to delete a conversation"));
            }
        } else if ([action isEqualToString:@"react"] || [action isEqualToString:@"edit"] ||
                   [action isEqualToString:@"unsend"] || [action isEqualToString:@"delete_message"]) {
            NSString *msgGuid = req[@"message"];
            NSInteger partIndex = [req[@"part"] integerValue];
            if (![msgGuid isKindOfClass:[NSString class]] || msgGuid.length == 0) {
                respond(reqId, failure(@"no message id given")); return;
            }
            loadMessage(msgGuid, ^(id message) {
                @try {
                    if (!message) { respond(reqId, failure(@"Messages could not load message %@", msgGuid)); return; }
                    BOOL deleting = [action isEqualToString:@"delete_message"];
                    id part = deleting ? nil : messagePart(message, partIndex);
                    if (!part && !deleting) { respond(reqId, failure(@"message %@ has no part %ld", msgGuid, (long)partIndex)); return; }

                    if ([action isEqualToString:@"react"]) {
                        long long type = [req[@"type"] longLongValue];
                        Class tapbackClass = NSClassFromString(@"IMTapback");
                        Class senderClass = NSClassFromString(@"IMTapbackSender");
                        if (!tapbackClass || !senderClass) { respond(reqId, failure(@"this macOS has no tapback sender")); return; }
                        id tapback = ((id (*)(id, SEL, long long))objc_msgSend)(
                            tapbackClass, S(@"tapbackWithAssociatedMessageType:"), type);
                        if (!tapback) { respond(reqId, failure(@"unknown tapback type %lld", type)); return; }
                        id sender = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
                            [senderClass alloc], S(@"initWithTapback:chat:messagePartChatItem:"), tapback, chat, part);
                        ((void (*)(id, SEL))objc_msgSend)(sender, S(@"send"));
                        respond(reqId, @{@"ok": @YES});
                    } else if ([action isEqualToString:@"edit"]) {
                        NSString *text = req[@"text"];
                        if (![text isKindOfClass:[NSString class]] || text.length == 0) { respond(reqId, failure(@"no new text given")); return; }
                        if ([part respondsToSelector:S(@"canEditMessageText")] &&
                            !((BOOL (*)(id, SEL))objc_msgSend)(part, S(@"canEditMessageText"))) {
                            respond(reqId, failure(@"Messages says this message can no longer be edited")); return;
                        }
                        if (![chat respondsToSelector:S(@"editMessageItem:atPartIndex:withNewPartText:backwardCompatabilityText:")]) {
                            respond(reqId, failure(@"this macOS cannot edit messages")); return;
                        }
                        NSAttributedString *newText = [[NSAttributedString alloc] initWithString:text];
                        NSAttributedString *fallback = [[NSAttributedString alloc] initWithString:
                            [NSString stringWithFormat:@"Edited to “%@”", text]];
                        ((void (*)(id, SEL, id, NSInteger, id, id))objc_msgSend)(
                            chat, S(@"editMessageItem:atPartIndex:withNewPartText:backwardCompatabilityText:"),
                            messageItemOf(message), partIndex, newText, fallback);
                        respond(reqId, @{@"ok": @YES});
                    } else if ([action isEqualToString:@"unsend"]) {
                        if ([part respondsToSelector:S(@"canRetract")] &&
                            !((BOOL (*)(id, SEL))objc_msgSend)(part, S(@"canRetract"))) {
                            respond(reqId, failure(@"Messages says this message can no longer be unsent")); return;
                        }
                        if (![chat respondsToSelector:S(@"retractMessagePart:")]) {
                            respond(reqId, failure(@"this macOS cannot unsend messages")); return;
                        }
                        ((void (*)(id, SEL, id))objc_msgSend)(chat, S(@"retractMessagePart:"), part);
                        respond(reqId, @{@"ok": @YES});
                    } else {
                        if (![chat respondsToSelector:S(@"deleteChatItems:")]) {
                            respond(reqId, failure(@"this macOS cannot delete single messages")); return;
                        }
                        // Move the whole message to Recently Deleted by its id. This
                        // also works for a tapback or the note an unsent message
                        // leaves, which have no bubble of their own to delete.
                        id reg = chatRegistry();
                        SEL move = S(@"moveMessagesWithGUIDsToRecentlyDeleted:deleteDate:synchronously:completionHandler:");
                        if ([reg respondsToSelector:move]) {
                            ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(reg, move, @[msgGuid], [NSDate date], YES, ^(id a, id b) {});
                            respond(reqId, @{@"ok": @YES, @"how": @"registry"});
                            return;
                        }
                        NSArray *items = messageChatItems(message);
                        if (items.count == 0) { respond(reqId, failure(@"Messages shows nothing for message %@", msgGuid)); return; }
                        ((void (*)(id, SEL, id))objc_msgSend)(chat, S(@"deleteChatItems:"), items);
                        respond(reqId, @{@"ok": @YES, @"how": @"items"});
                    }
                } @catch (NSException *e) {
                    respond(reqId, failure(@"Messages raised %@: %@", e.name, e.reason));
                }
            });
        } else {
            respond(reqId, failure(@"unknown action %@", action));
        }
    } @catch (NSException *e) {
        respond(reqId, failure(@"Messages raised %@: %@", e.name, e.reason));
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Mailbox
// ─────────────────────────────────────────────────────────────────────────────

static void scanMailbox(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in [fm contentsOfDirectoryAtPath:gDir error:nil]) {
        if (![name hasPrefix:@"req-"] || ![name hasSuffix:@".json"]) continue;
        NSString *path = [gDir stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:path];
        [fm removeItemAtPath:path error:nil];
        NSString *reqId = [[name substringFromIndex:4] stringByDeletingPathExtension];
        id req = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![req isKindOfClass:[NSDictionary class]]) { respond(reqId, failure(@"unreadable request")); continue; }
        handleRequest(reqId, req);
    }
}

static void startMailbox(void) {
    gDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"cider-msg"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:gDir withIntermediateDirectories:YES attributes:nil error:nil];
    // Leftovers from a previous run of Messages mean nothing now
    for (NSString *name in [fm contentsOfDirectoryAtPath:gDir error:nil])
        [fm removeItemAtPath:[gDir stringByAppendingPathComponent:name] error:nil];

    NSDictionary *status = @{@"pid": @(getpid()), @"version": @(CIDER_HELPER_VERSION),
                             @"started": @([[NSDate date] timeIntervalSince1970])};
    [[NSJSONSerialization dataWithJSONObject:status options:0 error:nil]
        writeToFile:[gDir stringByAppendingPathComponent:@"helper.json"] atomically:YES];

    int fd = open([gDir fileSystemRepresentation], O_EVTONLY);
    if (fd >= 0) {
        gDirSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd,
                                            DISPATCH_VNODE_WRITE, dispatch_get_main_queue());
        dispatch_source_set_event_handler(gDirSource, ^{ scanMailbox(); });
        dispatch_source_set_cancel_handler(gDirSource, ^{ close(fd); });
        dispatch_resume(gDirSource);
    }
    // Safety net in case a folder event is missed
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                              2 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
    dispatch_source_set_event_handler(gTimer, ^{ scanMailbox(); });
    dispatch_resume(gTimer);
}

__attribute__((constructor)) static void ciderMsgHelperLoad(void) {
    @autoreleasepool {
        // Do nothing unless this really is Messages.app
        if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.MobileSMS"]) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            startMailbox();
        });
    }
}
