CC ?= gcc
CFLAGS ?= -O2 -Wall -Wextra
LIBS = $(shell sdl2-config --libs) -lSDL2_ttf -lSDL2_image -lGLESv2 -lm
piplayer-orb: orb.c
	$(CC) $(CFLAGS) $(shell sdl2-config --cflags) -o $@ $< $(LIBS)
clean:
	rm -f piplayer-orb
