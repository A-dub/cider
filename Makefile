CC     = clang
CFLAGS = -framework Foundation -framework CoreData -framework Security \
         -Wall -Wno-deprecated-declarations \
         -fobjc-arc -lsqlite3
TARGET = cider
SRCDIR = src
SRC    = $(SRCDIR)/main.m $(SRCDIR)/core.m $(SRCDIR)/notes.m \
         $(SRCDIR)/reminders.m $(SRCDIR)/sync.m $(SRCDIR)/imessage.m

.PHONY: all clean install test test-legacy test-sync

all: $(TARGET)

$(TARGET): $(SRC) $(SRCDIR)/cider.h
	$(CC) $(CFLAGS) -I$(SRCDIR) -o $(TARGET) $(SRC)
	@echo "Built: ./$(TARGET)"

install: $(TARGET)
	cp $(TARGET) /usr/local/bin/$(TARGET)
	@echo "Installed to /usr/local/bin/$(TARGET)"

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

clean:
	rm -f $(TARGET)
