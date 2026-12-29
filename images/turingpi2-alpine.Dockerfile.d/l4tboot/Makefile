# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
CFLAGS ?= -O2
override CFLAGS += -Wall -Wextra -std=gnu11
PREFIX ?= /usr/local

l4tboot: l4tboot.c
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

install: l4tboot
	install -D -m 0755 l4tboot $(DESTDIR)$(PREFIX)/bin/l4tboot

clean:
	rm -f l4tboot

.PHONY: install clean
