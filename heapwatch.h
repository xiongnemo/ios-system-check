// A watch over the process's own heap while something else runs: blocks of every small size, filled with a pattern that
// depends on where they are, lie between the blocks a driver allocates. What writes past the end of a small block, or
// into one it has already given back, writes into one of these, and heapwatch_end says so. A heap that was written over
// otherwise shows itself much later, as a crash in an allocation that has nothing to do with it (2027-01-01: a game on
// the K40 port closed itself in the copy of a render pass descriptor, "nanov2_guard_corruption_detected").
#ifndef HEAPWATCH_H
#define HEAPWATCH_H
#include <stddef.h>

/* Before the thing watched: the blocks made, every second one given back for others to take. */
void heapwatch_start(void);

/*
 * After it: how many of the watched blocks were written over (0: none), the first of them described in text. Then the
 * blocks the watched thing gave back are taken and filled, and looked at by the next heapwatch_end: what is written into
 * one of them came too late. The process's other zones are checked as well (malloc_zone_check): a damaged one counts 1.
 */
unsigned heapwatch_end(char *text, size_t size);

/* What the watch has done since the start of the process: looks, blocks looked at, blocks malloc would not give (a watch
 * that looked at nothing has found nothing) */
void heapwatch_count(unsigned long *looks, unsigned long *blocks, unsigned long *not_made);

/* Whether the watch sees a write: one block of its own written over by it, looked for, and put right. */
int heapwatch_selftest(char *text, size_t size);

#endif
