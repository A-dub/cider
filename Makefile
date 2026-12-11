CC     = clang
CFLAGS = -framework Foundation -framework CoreData -framework Security \
         -framework Contacts \
         -Wall -Wno-deprecated-declarations \
         -fobjc-arc -lsqlite3
TARGET = cider
SRCDIR = src
SRC    = $(SRCDIR)/main.m $(SRCDIR)/core.m $(SRCDIR)/notes.m \
         $(SRCDIR)/reminders.m $(SRCDIR)/sync.m $(SRCDIR)/imessage.m \
         $(SRCDIR)/contacts.m $(SRCDIR)/msgapi.m

# The small library cider loads into Messages.app for send, react, edit,
# unsend, typing, read/unread and delete (see helper/msghelper.m).
HELPER     = cider-msg-helper.dylib
HELPER_SRC = helper/msghelper.m
LIBDIR     = /usr/local/lib/cider

.PHONY: all clean install test test-msg test-legacy test-sync

all: $(TARGET) $(HELPER)

$(TARGET): $(SRC) $(SRCDIR)/cider.h
	$(CC) $(CFLAGS) -I$(SRCDIR) -o $(TARGET) $(SRC)
	@echo "Built: ./$(TARGET)"

$(HELPER): $(HELPER_SRC)
	$(CC) -dynamiclib -framework Foundation -framework Contacts -fobjc-arc -Wall -o $(HELPER) $(HELPER_SRC)
	@echo "Built: ./$(HELPER)"

install: $(TARGET) $(HELPER)
	cp $(TARGET) /usr/local/bin/$(TARGET)
	mkdir -p $(LIBDIR)
	cp $(HELPER) $(LIBDIR)/$(HELPER)
	@echo "Installed to /usr/local/bin/$(TARGET) and $(LIBDIR)/$(HELPER)"

# Safe suite: only touches notes it creates in the "Cider Tests" folder and
# verifies afterwards that nothing else changed.
test: $(TARGET)
	./tests/test-robust.sh ./$(TARGET)

# Older suite. It finds notes by title across all folders and exercises
# settings and templates, so it can change real notes. Run it with care.
test-legacy: $(TARGET)
	./tests/test.sh ./$(TARGET)

test-sync: $(TARGET)
	./tests/test-sync.sh ./$(TARGET)

# Messages suite: sends real messages, but only to the number you give it.
#   make test-msg TO=+15551234567
test-msg: $(TARGET) $(HELPER)
	./tests/test-msg.sh ./$(TARGET) --to "$(TO)"

clean:
	rm -f $(TARGET) $(HELPER)
