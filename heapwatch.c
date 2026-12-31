// heapwatch.h: blocks of a known pattern between everybody else's, looked at again afterwards.
#include "heapwatch.h"
#include <malloc/malloc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/*
 * The sizes: all sixteen of the nano zone (up to 256 bytes, where descriptors, small arrays and most objects are), then
 * the tiny zone's and the small zone's, fewer of them. A block is always a whole one of its size, so that the byte after
 * the neighbour's last is the first of ours.
 */
static const struct {
	uint16_t bytes, count;
} classes[] = {
	{ 16, 128 }, { 32, 128 }, { 48, 128 }, { 64, 128 }, { 80, 128 }, { 96, 128 }, { 112, 128 }, { 128, 128 },
	{ 144, 128 }, { 160, 128 }, { 176, 128 }, { 192, 128 }, { 208, 128 }, { 224, 128 }, { 240, 128 }, { 256, 128 },
	{ 288, 32 }, { 336, 32 }, { 512, 32 }, { 768, 32 }, { 1008, 32 }, { 1536, 16 }, { 2048, 16 }, { 4096, 16 },
};
#define CLASSES         (sizeof(classes) / sizeof(classes[0]))
#define MOST            128

static uint64_t *g_kept[CLASSES][MOST];         /* there while the watched thing runs */
static uint64_t *g_late[CLASSES][MOST];         /* taken after it: what it had given back, held until the next end */

static unsigned long g_looks, g_blocks, g_not_made;

static uint64_t
pattern(const uint64_t *at)
{
	return ((uint64_t)(uintptr_t)at * 0x9e3779b97f4a7c15ull) ^ 0x5ca1ab1e0ddba11ull;
}

static void
fill(uint64_t *block, size_t bytes)
{
	for (size_t i = 0; i < bytes / 8; i++) {
		block[i] = pattern(block + i);
	}
}

/* 1 when the block is not as it was filled; the first time in a look, described: where in it, and up to sixteen of the
 * bytes put there (a pointer, a length or a colour says who wrote them; the heap is this application's alone) */
static unsigned
differs(const uint64_t *block, size_t bytes, const char *when, char *text, size_t size, unsigned found)
{
	const uint8_t *p = (const uint8_t *)block;
	size_t first = bytes, last = 0;

	if (block == NULL) {
		return 0;
	}
	g_blocks++;
	for (size_t i = 0; i < bytes; i++) {
		uint64_t want = pattern(block + i / 8);

		if (p[i] != ((const uint8_t *)&want)[i % 8]) {
			first = first == bytes ? i : first;
			last = i;
		}
	}
	if (first == bytes) {
		return 0;
	}
	if (found == 0 && size != 0) {
		int n = snprintf(text, size, "a block of %zu bytes was written over %s, bytes %zu to %zu:", bytes, when, first, last);

		for (size_t i = first; i < bytes && i < first + 16 && n > 0 && (size_t)n < size; i++) {
			n += snprintf(text + n, size - (size_t)n, " %02x", p[i]);
		}
	}
	return 1;
}

static unsigned
look(uint64_t *blocks[CLASSES][MOST], const char *when, char *text, size_t size, unsigned found)
{
	for (size_t c = 0; c < CLASSES; c++) {
		for (size_t i = 0; i < classes[c].count; i++) {
			found += differs(blocks[c][i], classes[c].bytes, when, text, size, found);
		}
	}
	return found;
}

static void
release(uint64_t *blocks[CLASSES][MOST])
{
	for (size_t c = 0; c < CLASSES; c++) {
		for (size_t i = 0; i < classes[c].count; i++) {
			free(blocks[c][i]);
			blocks[c][i] = NULL;
		}
	}
}

void
heapwatch_start(void)
{
	release(g_kept);
	for (size_t c = 0; c < CLASSES; c++) {
		uint64_t *between[MOST];

		/* (made in turn, then every second one given back: a free block beside each of ours) */
		for (size_t i = 0; i < classes[c].count; i++) {
			if ((g_kept[c][i] = malloc(classes[c].bytes)) != NULL) {
				fill(g_kept[c][i], classes[c].bytes);
			} else {
				g_not_made++;
			}
			between[i] = malloc(classes[c].bytes);
		}
		for (size_t i = 0; i < classes[c].count; i++) {
			free(between[i]);
		}
	}
}

unsigned
heapwatch_end(char *text, size_t size)
{
	unsigned found = 0;

	if (size != 0) {
		text[0] = 0;
	}
	g_looks++;
	found = look(g_kept, "while the test ran", text, size, found);
	found = look(g_late, "after it had been given back (by this test or the one before)", text, size, found);
	if (!malloc_zone_check(NULL)) {
		if (found == 0 && size != 0) {
			snprintf(text, size, "malloc_zone_check: a zone's own records are damaged");
		}
		found++;
	}
	release(g_kept);
	release(g_late);
	for (size_t c = 0; c < CLASSES; c++) {
		for (size_t i = 0; i < classes[c].count; i++) {
			if ((g_late[c][i] = malloc(classes[c].bytes)) != NULL) {
				fill(g_late[c][i], classes[c].bytes);
			} else {
				g_not_made++;
			}
		}
	}
	return found;
}

void
heapwatch_count(unsigned long *looks, unsigned long *blocks, unsigned long *not_made)
{
	*looks = g_looks;
	*blocks = g_blocks;
	*not_made = g_not_made;
}

int
heapwatch_selftest(char *text, size_t size)
{
	unsigned clean, seen;
	uint64_t *victim;

	heapwatch_start();
	clean = look(g_kept, "before anything ran", text, size, 0);
	/* (as eight bytes past the end of the 48-byte block in front of it would) */
	victim = g_kept[2][7];
	if (victim == NULL) {
		release(g_kept);
		return 0;
	}
	victim[0] = 0x4141414141414141ull;
	seen = look(g_kept, "by the self-test", text, size, 0);
	release(g_kept);
	return clean == 0 && seen == 1;
}
