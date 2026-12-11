/**
 * contacts.m — Contacts lookups for `cider msg`
 *
 * Two jobs:
 *   • turn a phone number or email into a name for display
 *   • turn a name into the phone numbers and emails it could mean, so a
 *     message can be addressed by name without ever guessing between people
 *
 * Contacts come from the system address book. For tests, set
 * CIDER_CONTACTS_FILE to a JSON file and that is used instead:
 *   [{"name": "Ann Lee", "org": "", "nickname": "",
 *     "phones": [{"label": "mobile", "value": "(555) 010-0100"}],
 *     "emails": [{"label": "home", "value": "ann@example.com"}]}]
 */

#import "cider.h"
#import <Contacts/Contacts.h>

// ─────────────────────────────────────────────────────────────────────────────
// Handles (phone numbers and emails as Messages writes them)
// ─────────────────────────────────────────────────────────────────────────────

// YES for an email address, or something made only of phone-number characters
// with at least three digits ("+1 (555) 010-0100", "5550100", "32665").
BOOL ciderLooksLikeHandle(NSString *s) {
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0) return NO;
    if ([s containsString:@"@"]) return [s rangeOfString:@" "].location == NSNotFound;
    NSCharacterSet *phoneChars = [NSCharacterSet characterSetWithCharactersInString:@"+0123456789 -.()"];
    if ([s rangeOfCharacterFromSet:[phoneChars invertedSet]].location != NSNotFound) return NO;
    NSUInteger digits = 0;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= '0' && c <= '9') digits++;
    }
    return digits >= 3;
}

// "+1 (317) 555-0100" → "+13175550100", "3175550100" → "+13175550100",
// "Ann@Example.com" → "ann@example.com". Ten-digit numbers are taken to be
// North American. Returns nil for anything that is not a handle.
NSString *ciderNormalizeHandle(NSString *raw) {
    if (!raw || !ciderLooksLikeHandle(raw)) return nil;
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s containsString:@"@"]) return [s lowercaseString];
    BOOL plus = [s hasPrefix:@"+"];
    NSMutableString *d = [NSMutableString string];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= '0' && c <= '9') [d appendFormat:@"%C", c];
    }
    if (plus) return [@"+" stringByAppendingString:d];
    if (d.length == 10) return [@"+1" stringByAppendingString:d];
    if (d.length == 11 && [d hasPrefix:@"1"]) return [@"+" stringByAppendingString:d];
    return d;
}

// Key used to compare two handles: emails as-is, phone numbers by their last
// ten digits so "+1 317…", "1 317…" and "317…" all meet.
static NSString *handleKey(NSString *handle) {
    NSString *n = ciderNormalizeHandle(handle);
    if (!n) return nil;
    if ([n containsString:@"@"]) return n;
    NSString *digits = [n hasPrefix:@"+"] ? [n substringFromIndex:1] : n;
    return digits.length > 10 ? [digits substringFromIndex:digits.length - 10] : digits;
}

BOOL ciderHandlesMatch(NSString *a, NSString *b) {
    NSString *ka = handleKey(a), *kb = handleKey(b);
    return ka && kb && [ka isEqualToString:kb];
}

// ─────────────────────────────────────────────────────────────────────────────
// Loading contacts
// ─────────────────────────────────────────────────────────────────────────────

static NSArray *gContacts = nil;        // loaded once per run
static NSString *gContactsError = nil;  // why loading failed, if it did
static BOOL gContactsTried = NO;

static NSDictionary *makeContact(NSString *ident, NSString *name, NSString *nickname,
                                 NSString *org, NSArray *handles) {
    NSString *display = name.length ? name : (org.length ? org : (nickname.length ? nickname : @"(no name)"));
    return @{@"id": ident ?: @"", @"name": display, @"nickname": nickname ?: @"",
             @"org": org ?: @"", @"handles": handles ?: @[]};
}

static void addHandle(NSMutableArray *handles, NSString *kind, NSString *label, NSString *value) {
    NSString *norm = ciderNormalizeHandle(value);
    if (!norm) return;
    for (NSDictionary *h in handles) if ([h[@"handle"] isEqualToString:norm]) return;
    [handles addObject:@{@"kind": kind, @"label": label.length ? label : kind,
                         @"value": value, @"handle": norm}];
}

// Contacts in the plain form used by the test fixture and by cider's helper:
// [{id?, name, nickname?, org?, phones: [{label, value}], emails: [{label, value}]}]
static NSArray *contactsFromPlain(NSArray *plain, NSString *idPrefix) {
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger n = 0;
    for (id c in plain) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        NSMutableArray *handles = [NSMutableArray array];
        for (NSDictionary *p in ([c[@"phones"] isKindOfClass:[NSArray class]] ? c[@"phones"] : @[]))
            if ([p isKindOfClass:[NSDictionary class]]) addHandle(handles, @"phone", p[@"label"], p[@"value"]);
        for (NSDictionary *e in ([c[@"emails"] isKindOfClass:[NSArray class]] ? c[@"emails"] : @[]))
            if ([e isKindOfClass:[NSDictionary class]]) addHandle(handles, @"email", e[@"label"], e[@"value"]);
        n++;
        NSString *ident = [c[@"id"] isKindOfClass:[NSString class]] && [c[@"id"] length]
            ? c[@"id"] : [NSString stringWithFormat:@"%@-%lu", idPrefix, (unsigned long)n];
        [out addObject:makeContact(ident, c[@"name"], c[@"nickname"], c[@"org"], handles)];
    }
    return out;
}

static NSArray *loadFixture(NSString *path, NSString **err) {
    NSData *data = [NSData dataWithContentsOfFile:[path stringByExpandingTildeInPath]];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![json isKindOfClass:[NSArray class]]) {
        if (err) *err = [NSString stringWithFormat:@"CIDER_CONTACTS_FILE (%@) is not a JSON list of contacts", path];
        return nil;
    }
    return contactsFromPlain(json, @"fixture");
}

// macOS only lets a program read Contacts after the person allows it, and it
// can only ask when the program was started from an app that is able to show
// the question. Returns nil (no error text) when access is simply unavailable.
static NSArray *loadAddressBook(NSString **err) {
    CNContactStore *store = [[CNContactStore alloc] init];
    CNAuthorizationStatus status = [CNContactStore authorizationStatusForEntityType:CNEntityTypeContacts];
    if (status == CNAuthorizationStatusNotDetermined) {
        __block BOOL granted = NO;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [store requestAccessForEntityType:CNEntityTypeContacts
                        completionHandler:^(BOOL ok, NSError *e) { granted = ok; dispatch_semaphore_signal(sem); }];
        // Wait for the person when there is one; otherwise move on quickly.
        int64_t wait = (isatty(STDIN_FILENO) ? 60 : 2) * (int64_t)NSEC_PER_SEC;
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, wait)) != 0 || !granted) return nil;
    } else if (status != CNAuthorizationStatusAuthorized) {
        return nil;
    }

    NSArray *keys = @[CNContactIdentifierKey, CNContactGivenNameKey, CNContactFamilyNameKey,
                      CNContactNicknameKey, CNContactOrganizationNameKey,
                      CNContactPhoneNumbersKey, CNContactEmailAddressesKey];
    CNContactFetchRequest *req = [[CNContactFetchRequest alloc] initWithKeysToFetch:keys];
    req.unifyResults = YES;
    NSMutableArray *out = [NSMutableArray array];
    NSError *fetchErr = nil;
    [store enumerateContactsWithFetchRequest:req error:&fetchErr usingBlock:^(CNContact *c, BOOL *stop) {
        NSMutableArray *handles = [NSMutableArray array];
        for (CNLabeledValue<CNPhoneNumber *> *p in c.phoneNumbers)
            addHandle(handles, @"phone", p.label ? [CNLabeledValue localizedStringForLabel:p.label] : nil, p.value.stringValue);
        for (CNLabeledValue<NSString *> *e in c.emailAddresses)
            addHandle(handles, @"email", e.label ? [CNLabeledValue localizedStringForLabel:e.label] : nil, e.value);
        NSString *name = [[NSString stringWithFormat:@"%@ %@", c.givenName ?: @"", c.familyName ?: @""]
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        [out addObject:makeContact(c.identifier, name, c.nickname, c.organizationName, handles)];
    }];
    if (fetchErr && out.count == 0) {
        if (err) *err = [NSString stringWithFormat:@"could not read Contacts: %@", fetchErr.localizedDescription];
        return nil;
    }
    return out;
}

static BOOL gHelperTried = NO;

// Every contact, or nil with *err set. Loaded once per run. Sources, in order:
// the test fixture, the address book directly, then cider's helper inside
// Messages (which can read Contacts even where cider itself is not allowed
// to). The helper is only started for this when mayStartHelper is YES.
static NSArray *loadContacts(BOOL mayStartHelper, NSString **err) {
    if (gContacts) return gContacts;
    if (!gContactsTried) {
        gContactsTried = YES;
        NSString *why = nil;
        const char *fixture = getenv("CIDER_CONTACTS_FILE");
        if (fixture && *fixture) {
            gContacts = loadFixture(@(fixture), &why);
            gContactsError = why;
            gHelperTried = YES;   // a fixture never falls back to real contacts
        } else {
            gContacts = loadAddressBook(&why);
            gContactsError = why;
        }
    }
    if (!gContacts && (!gHelperTried || mayStartHelper)) {
        if (mayStartHelper) gHelperTried = YES;
        NSArray *plain = msgHelperContacts(mayStartHelper);
        if (plain) gContacts = contactsFromPlain(plain, @"contact");
    }
    if (!gContacts && err) {
        *err = gContactsError ?: @"cider cannot read Contacts from here. Run it once from Terminal and click Allow "
                                  @"when macOS asks, or let it read them through its helper in Messages "
                                  @"('cider msg helper start').";
    }
    return gContacts;
}

NSArray *ciderContacts(NSString **err) { return loadContacts(NO, err); }

// ─────────────────────────────────────────────────────────────────────────────
// Handle → name (for display)
// ─────────────────────────────────────────────────────────────────────────────

// The contact name for a phone number or email, or the handle itself when
// there is no match or Contacts cannot be read. Never fails loudly: this is
// only used to make lists nicer to read.
NSString *ciderContactNameForHandle(NSString *handle) {
    static NSMutableDictionary *byKey = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        byKey = [NSMutableDictionary dictionary];
        for (NSDictionary *c in (ciderContacts(NULL) ?: @[])) {
            for (NSDictionary *h in c[@"handles"]) {
                NSString *k = handleKey(h[@"handle"]);
                if (k && !byKey[k]) byKey[k] = c[@"name"];
            }
        }
    });
    if (handle.length == 0) return handle;
    NSString *k = handleKey(handle);
    return (k && byKey[k]) ? byKey[k] : handle;
}

// ─────────────────────────────────────────────────────────────────────────────
// Name → candidates (for addressing a message)
// ─────────────────────────────────────────────────────────────────────────────

static NSString *fold(NSString *s) {
    return [[s ?: @"" stringByFoldingWithOptions:(NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch)
                                           locale:nil]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSArray *words(NSString *s) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *w in [fold(s) componentsSeparatedByCharactersInSet:
                         [[NSCharacterSet alphanumericCharacterSet] invertedSet]])
        if (w.length) [out addObject:w];
    return out;
}

// Every phone number and email that `query` could mean, one entry per handle:
//   {name, org, label, kind, value, handle, contactId}
// A contact matches when every word of the query starts some word of its name,
// nickname or organization. If any contact's name equals the query exactly,
// only exact matches are returned ("Ann Lee" does not also offer "Ann Leeson").
// Sorted by name, then organization, then contact — a stable order, so the
// numbers shown to the person are the numbers --pick takes.
NSArray *ciderContactCandidates(NSString *query, NSString **err) {
    NSArray *contacts = loadContacts(YES, err);
    if (!contacts) return nil;
    NSArray *qWords = words(query);
    if (qWords.count == 0) return @[];
    NSString *qFolded = [qWords componentsJoinedByString:@" "];

    NSMutableArray *matched = [NSMutableArray array], *exact = [NSMutableArray array];
    for (NSDictionary *c in contacts) {
        NSArray *hay = words([NSString stringWithFormat:@"%@ %@ %@", c[@"name"], c[@"nickname"], c[@"org"]]);
        BOOL all = YES;
        for (NSString *q in qWords) {
            BOOL hit = NO;
            for (NSString *w in hay) if ([w hasPrefix:q]) { hit = YES; break; }
            if (!hit) { all = NO; break; }
        }
        if (!all) continue;
        [matched addObject:c];
        if ([[words(c[@"name"]) componentsJoinedByString:@" "] isEqualToString:qFolded]) [exact addObject:c];
    }
    NSArray *use = exact.count ? exact : matched;
    use = [use sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult r = [a[@"name"] caseInsensitiveCompare:b[@"name"]];
        if (r == NSOrderedSame) r = [a[@"org"] caseInsensitiveCompare:b[@"org"]];
        if (r == NSOrderedSame) r = [a[@"id"] compare:b[@"id"]];
        return r;
    }];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *c in use) {
        for (NSDictionary *h in c[@"handles"]) {
            [out addObject:@{@"name": c[@"name"], @"org": c[@"org"], @"contactId": c[@"id"],
                             @"label": h[@"label"], @"kind": h[@"kind"],
                             @"value": h[@"value"], @"handle": h[@"handle"]}];
        }
    }
    return out;
}
